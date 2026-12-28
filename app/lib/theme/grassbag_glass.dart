import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, ValueListenable, defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
// ignore: implementation_imports
import 'package:liquid_glass_widgets/src/renderer/glass_materialize_scope.dart';
// ignore: implementation_imports
import 'package:liquid_glass_widgets/src/renderer/liquid_glass_self_scale_scope.dart';

import '../services/native_bridge.dart';
import '../ui_adapter/ui_adapter.dart';
import 'apple_native_widgets.dart';
import 'grassbag_theme.dart';
import 'grassbag_web_liquid_glass_engine.dart';
import 'kyant_liquid_glass.dart';
import 'uiui_glass_motion.dart';

export 'grassbag_web_liquid_glass_engine.dart'
    show
        GrassBagWebBackdropCaptureContext,
        GrassBagWebBackdropController,
        GrassBagWebBackdropRegistry,
        GrassBagWebBackdropScope,
        GrassBagWebBackdropSnapshot,
        GrassBagWebGlassStyle,
        GrassBagWebInteractiveGlassButton,
        GrassBagWebInteractiveGlassSurface,
        GrassBagWebLiquidGlass,
        GrassBagWebLiquidGlassEngine,
        GrassBagWebLiquidSegmentedControl,
        GrassBagWebLiquidSlider,
        GrassBagWebLiquidSwitch;

export 'apple_native_widgets.dart'
    show
        GrassBagAppleNativeGlassBackdrop,
        GrassBagAppleNativeSegmentedControl,
        GrassBagAppleNativeSlider,
        GrassBagAppleNativeSwitch,
        GrassBagAppleNativeUi,
        GrassBagMacWindowDragArea;

export 'kyant_liquid_glass.dart'
    show
        KyantDampedDragController,
        KyantGlassAncestorScope,
        KyantHighlightKind,
        KyantInteractiveGlassButton,
        KyantInteractiveGlassSurface,
        KyantLiquidGlass,
        KyantLiquidGlassEngine,
        KyantLiquidGlassStyle,
        KyantLiquidSegmentedControl,
        KyantLiquidSlider,
        KyantLiquidSwitch;

export 'uiui_glass_motion.dart'
    show
        UiUiFlexAnimator,
        UiUiFlexSolver,
        UiUiFlexSpec,
        UiUiFlexTarget,
        UiUiFlexVariant,
        UiUiGlassSprings,
        UiUiLiquidLensController,
        UiUiLiquidLensStyle,
        UiUiSheetCurveSeven,
        UiUiSpring,
        UiUiSpringChannel,
        UiUiSpringCurve;

/// Centralized Apple iOS 27 & Kyant0 Liquid Glass material system for GrassBag.
///
/// Built strictly on `liquid_glass_widgets` 1.19.0's simulator-calibrated
/// [LiquidGlassSettings.ios27Light] / [LiquidGlassSettings.ios27Dark] /
/// [LiquidGlassSettings.ios27Indicator] optics and Apple's 2-layer separation rule:
/// - **Layer 1 (Content)**: Calm, clean, borderless (or whisper-hairline) continuous superellipse
///   surfaces (`GrassBagCard`, `GrassBagGroupedSection`, `GrassBagSheetSection`, `GrassBagTextField`)
///   — zero wireframe outlines, zero glass-on-glass clutter!
/// - **Layer 2 (Floating Chrome)**: Genuine iOS 27 `GlassLensModel.paraxial` + calibrated `frost`
///   cloud + folded optical bevel + dual-lobe `rimLight` (`lightIntensity: 0`, `fresnelStrength: 0`,
///   so Dark Mode never blooms into plastic neon white rings and Light Mode stays silky & legible).
/// - **Transient Lifted Lenses**: Real `_UILiquidLensView` paraxial water-droplet refraction +
///   Kyant0 chromatic dispersion on `GlassSwitch`, `GlassSlider`, and `GlassSegmentedControl`
///   (zero shaders at rest!).
abstract final class GrassBagGlassConfig {
  /// Default global Liquid Glass refraction & chromatic dispersion intensity (`0.0..1.0`).
  /// `0.0` = clean refraction with zero RGB fringing; `0.50` = Apple iOS 27 calibrated baseline;
  /// `1.0` = vivid prismatic refraction & chromatic dispersion across all floating chrome.
  static const double defaultOpticalStrength = 0.50;

  /// Reactive four-tier thermal / Battery Saver relief level synced from Android `PowerManager`:
  /// - `0`: Normal / LIGHT thermal (full Kyant0 single-pass Liquid Glass + full display Hz)
  /// - `1`: MODERATE thermal / Power Save (KEEP Liquid Glass optics intact! Cap display to 60Hz,
  ///        fast 3-channel prism, ~35Hz stream pacing)
  /// - `2`: SEVERE thermal (step `liquid` -> `frosted`, pause decorative pulse tickers, ~24Hz pacing)
  /// - `3`: CRITICAL+ thermal (emergency `solid` zero-blur survival mode)
  static final ValueNotifier<int> thermalReliefLevelNotifier = ValueNotifier<int>(0);

  static int get thermalReliefLevel => thermalReliefLevelNotifier.value;

  static set thermalReliefLevel(int value) {
    final clamped = value.clamp(0, 3);
    if (thermalReliefLevelNotifier.value != clamped) {
      thermalReliefLevelNotifier.value = clamped;
    }
  }

  /// True only when glass tier step-down (`liquid -> frosted / solid`) is actually engaged
  /// (`thermalReliefLevel >= 2`, i.e., Android `THERMAL_STATUS_SEVERE` or higher).
  static bool get thermalReliefActive => thermalReliefLevel >= 2;

  static set thermalReliefActive(bool active) {
    if (active) {
      if (thermalReliefLevel < 2) thermalReliefLevel = 2;
    } else {
      thermalReliefLevel = 0;
    }
  }

  /// Pure tier resolver applying [thermalReliefLevel] without requiring a [BuildContext].
  /// Keeps Liquid Glass intact at levels 0 & 1 (`NONE`, `LIGHT`, `MODERATE`, Power Save) so
  /// normal warm Android phones never lose Liquid Glass!
  static GrassBagGlassTier applyThermalRelief(
    GrassBagGlassTier requested, {
    int? levelOverride,
  }) {
    final level = (levelOverride ?? thermalReliefLevel).clamp(0, 3);
    if (level >= 3) return GrassBagGlassTier.solid;
    if (level >= 2 && requested == GrassBagGlassTier.liquid) {
      return GrassBagGlassTier.frosted;
    }
    return requested;
  }

  /// Optional test hook allowing widget tests to exercise the Android Kyant0 engine deterministically.
  @visibleForTesting
  static bool? kyantLiquidEngineOverrideForTesting;

  /// Optional test hook allowing widget/golden tests to force the non-Impeller
  /// full Android-parity optical Liquid Glass engine on or off deterministically.
  @visibleForTesting
  static bool? webOpticalEngineOverrideForTesting;

  /// Optional test hook allowing widget tests to exercise the native Impeller shader
  /// backdrop path deterministically.
  @visibleForTesting
  static bool? supportsNativeShaderBackdropOverrideForTesting;

  /// True when Impeller's native fragment-shader backdrop pipeline (`ImageFilter.shader`)
  /// is active (iOS, macOS, Android Impeller), so `GrassBagGlass` and `GrassBagGlassBarLayer`
  /// already render real single-pass optical refraction & frost without needing Skia/Web
  /// `BackdropFilter` double-wrap fallbacks.
  static bool get supportsNativeShaderBackdrop {
    final override = supportsNativeShaderBackdropOverrideForTesting;
    if (override != null) return override;
    return ui.ImageFilter.isShaderFilterSupported;
  }

  /// True on Flutter Web (SkWasm / CanvasKit WebGL2) and non-Impeller Skia hosts
  /// (`!ui.ImageFilter.isShaderFilterSupported`) where Impeller's `ImageFilter.shader`
  /// is unavailable, routing all floating chrome, buttons, sheets, switches, sliders,
  /// and segmented controls through our 1:1 Android-parity `grassbag_liquid_glass_web.frag`
  /// optical refraction & dispersion engine + live [GrassBagWebBackdropScope]!
  ///
  /// Native Impeller platforms (`Android`, `iOS`, `macOS` when `isShaderFilterSupported == true`)
  /// always return `false`, keeping every native pipeline 100% untouched.
  static bool get useWebOpticalLiquidEngine {
    final override = webOpticalEngineOverrideForTesting;
    if (override != null) return override;
    if (ui.ImageFilter.isShaderFilterSupported) return false;
    if (kIsWeb) return true;
    return !useKyantLiquidEngine && defaultTargetPlatform != TargetPlatform.iOS;
  }

  /// True on Android when rendering live Liquid Glass: routes all floating chrome, buttons,
  /// sheets, switches, sliders, and segmented controls through our faithful single-pass Kyant0
  /// `AndroidLiquidGlass` Impeller shader pipeline (`shaders/kyant_liquid_glass.frag`), matching
  /// iOS 26/27 & Kyant0 crystal refraction without `liquid_glass_widgets`'s milky multi-pass frost!
  static bool get useKyantLiquidEngine {
    final override = kyantLiquidEngineOverrideForTesting;
    if (override != null) return override;
    return !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  }

  /// Under moderate thermal / Power Save (`level >= 1`), cap chromatic aberration to the fast
  /// 3-channel bilinear prism while preserving full curved crystal refraction.
  static bool get shouldReduceKyantDispersion => thermalReliefLevel >= 1;

  /// Maps user-facing optical strength (`0.0..1.0`) onto shader `chromaticAberration` so:
  /// - `0.0` cleanly disables RGB channel splitting (`0.0`)
  /// - `0.5` preserves the exact calibrated iOS 27 default (`atDefault`)
  /// - `1.0` opens up rich prismatic corner/edge dispersion (`atMax`)
  static double scaleChromatic(
    double opticalStrength,
    double atDefault,
    double atMax,
  ) {
    final s = opticalStrength.clamp(0.0, 1.0);
    if (s <= 0.001) return 0.0;
    if (s <= defaultOpticalStrength) {
      return atDefault * (s / defaultOpticalStrength);
    }
    return atDefault +
        (atMax - atDefault) *
            ((s - defaultOpticalStrength) / (1.0 - defaultOpticalStrength));
  }

  /// Quality for persistent floating chrome (nav buttons, title capsule, floating composer, sheets).
  static GlassQuality chromeQualityFor(GrassBagGlassTier tier) {
    if (tier == GrassBagGlassTier.solid) return GlassQuality.minimal;
    if (kIsWeb) return GlassQuality.standard;
    return switch (tier) {
      GrassBagGlassTier.liquid => GlassQuality.premium,
      GrassBagGlassTier.frosted => GlassQuality.standard,
      GrassBagGlassTier.solid => GlassQuality.minimal,
    };
  }

  /// Quality for body glass platters (overview hero card, studio diorama) — single-pass `standard`.
  static GlassQuality cardQualityFor(GrassBagGlassTier tier) => switch (tier) {
        GrassBagGlassTier.liquid => GlassQuality.standard,
        GrassBagGlassTier.frosted => GlassQuality.standard,
        GrassBagGlassTier.solid => GlassQuality.minimal,
      };

  /// Calibrated Apple iOS 26/27 `GlassLensModel.paraxial` Liquid Glass for floating chrome:
  /// - `elevated: false` (`.clear` floating chrome: compact action pills, floating icon clusters):
  ///   genuinely high-transparency crystal glass (20% Light / 35% obsidian Dark, 3.5–4.5dp bokeh)
  ///   with crisp paraxial edge lensing and a single Apple specular `rimLight` (zero Snell bevel
  ///   folding, zero RGB triple-ghosting, zero quadruple rim stacking!).
  /// - `elevated: true` (`.regular` readable chrome: composer pill, in-chat search bar, text
  ///   selection toolbar, floating status banners): smooth optical diffusion (`blur: 9–11dp` +
  ///   `frost: 12dp`) + calibrated Light/Dark tint so foreground text stays WCAG AA/AAA sharp even
  ///   directly over scrolled prose and code blocks.
  static LiquidGlassSettings surfaceSettings(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    bool elevated = false,
    double opticalStrength = defaultOpticalStrength,
  }) {
    if (tier == GrassBagGlassTier.solid) {
      return LiquidGlassSettings(
        glassColor: t.cardSolid,
        blur: 0.0,
        frost: 0.0,
        frostOpacity: 0.0,
        thickness: 0.0,
        refractiveIndex: 1.0,
        lensModel: GlassLensModel.paraxial,
        chromaticAberration: 0.0,
        saturation: 1.0,
        ambientRim: 0.0,
        rimShade: 0.0,
        rimLight: 0.0,
        shadow: const [],
      );
    }
    if (tier == GrassBagGlassTier.frosted) {
      final blurSigma = elevated ? (kIsWeb ? 11.0 : 14.0) : (kIsWeb ? 8.5 : 10.0);
      if (t.isDark) {
        return LiquidGlassSettings(
          glassColor: Color.lerp(t.cardSolid, const Color(0xFF1A2231), 0.5)!
              .withValues(alpha: elevated ? 0.72 : 0.52),
          blur: blurSigma,
          frost: 0.0,
          frostOpacity: 0.0,
          thickness: 1.0,
          refractiveIndex: 1.01,
          lensModel: GlassLensModel.paraxial,
          chromaticAberration: 0.0,
          saturation: 1.0,
          lightAngle: 0.75 * math.pi,
          lightIntensity: 0.0,
          ambientStrength: 0.07,
          ambientRim: 0.0,
          fresnelStrength: 0.22,
          edgeAbsorption: 0.015,
          rimShade: 0.0,
          rimLight: 0.0,
          bodyShade: 0.04,
          specularSharpness: GlassSpecularSharpness.medium,
          shadow: const [],
        );
      }
      return LiquidGlassSettings(
        glassColor: const Color(0xFFFBFBFF).withValues(alpha: elevated ? 0.76 : 0.58),
        blur: blurSigma,
        frost: 0.0,
        frostOpacity: 0.0,
        thickness: 1.0,
        refractiveIndex: 1.01,
        lensModel: GlassLensModel.paraxial,
        chromaticAberration: 0.0,
        saturation: 1.0,
        lightAngle: 0.75 * math.pi,
        lightIntensity: 0.0,
        ambientStrength: 0.05,
        ambientRim: 0.0,
        fresnelStrength: 0.22,
        whitenStrength: elevated ? 0.06 : 0.10,
        whitenGated: true,
        edgeAbsorption: 0.012,
        rimShade: 0.0,
        rimLight: 0.0,
        bodyShade: 0.0,
        specularSharpness: GlassSpecularSharpness.medium,
        shadow: [
          BoxShadow(
            color: const Color(0x0E0A1424),
            blurRadius: elevated ? 16 : 12,
            offset: Offset(0, elevated ? 5 : 4),
          ),
        ],
      );
    }

    if (kIsWeb) {
      // Calibrated Apple iOS 27 WebGL Liquid Glass for `lightweight_glass.frag`:
      // - Real live `BackdropFilter` blur (tuned sigma 7.5–9.5 for crisp translucency + 60fps WebGL)
      // - Vibrant Rec.709 backdrop saturation (`1.42–1.54`) so scrolled colors shine through
      // - Native iOS 27 dual-lobe `rimLight`, meniscus `rimShade`, Beer-Lambert `edgeAbsorption`,
      //   and curved-corner grazing `fresnelStrength` rendered directly in WebGL.
      final s = opticalStrength.clamp(0.0, 1.0);
      final thickness = elevated ? (22.0 + 8.0 * s) : (20.0 + 8.0 * s);
      final ior = 1.20 + 0.10 * s;
      if (t.isDark) {
        return LiquidGlassSettings(
          glassColor: const Color(0xFFFFFFFF).withValues(alpha: elevated ? 0.18 : 0.12),
          blur: elevated ? 9.5 : 7.5,
          frost: 0.0,
          frostOpacity: 0.0,
          thickness: thickness,
          refractiveIndex: ior,
          lensModel: GlassLensModel.paraxial,
          chromaticAberration: 0.0,
          saturation: elevated ? 1.42 : 1.50,
          lightAngle: 0.75 * math.pi,
          lightIntensity: 0.16,
          ambientStrength: 0.04,
          ambientRim: 0.0,
          fresnelStrength: 0.34,
          edgeAbsorption: 0.045,
          rimShade: elevated ? 0.66 : 0.54,
          rimShadeEnds: 0.0,
          rimLight: elevated ? 0.96 : 1.00,
          bodyShade: elevated ? 0.22 : 0.14,
          specularSharpness: GlassSpecularSharpness.medium,
          shadow: const [],
        );
      }
      return LiquidGlassSettings(
        glassColor: const Color(0xFFFBFBFF).withValues(alpha: elevated ? 0.42 : 0.24),
        blur: elevated ? 9.5 : 7.5,
        frost: 0.0,
        frostOpacity: 0.0,
        thickness: thickness,
        refractiveIndex: ior,
        lensModel: GlassLensModel.paraxial,
        chromaticAberration: 0.0,
        saturation: elevated ? 1.46 : 1.54,
        lightAngle: 0.75 * math.pi,
        lightIntensity: 0.14,
        ambientStrength: 0.03,
        ambientRim: 0.0,
        fresnelStrength: 0.36,
        whitenStrength: elevated ? 0.06 : 0.08,
        whitenGated: true,
        edgeAbsorption: 0.042,
        rimShade: elevated ? 0.62 : 0.50,
        rimShadeEnds: 0.20,
        rimLight: elevated ? 0.92 : 0.98,
        bodyShade: 0.0,
        specularSharpness: GlassSpecularSharpness.medium,
        shadow: [
          BoxShadow(
            color: const Color(0x0E0A1424),
            blurRadius: elevated ? 16 : 12,
            offset: Offset(0, elevated ? 5 : 4),
          ),
        ],
      );
    }

    final s = opticalStrength.clamp(0.0, 1.0);
    // Authentic Apple iOS 26/27 simulator-calibrated paraxial Liquid Glass physics:
    // - Unified 135° (`0.75 * pi`) directional top-left lighting across Light & Dark (zero upside-down Dark bevels!)
    // - Zero `ambientRim` (`0.0`) so `uEdgeConfig.x` never fires the `+0.256` 360° white plastic ring
    // - Native iOS 27 `rimShade` half-point darkened bubble outline + `rimLight` inner specular lobe
    // - Translucent `frostOpacity` (`0.22–0.58`) on clear/elevated chrome so scrolled colors refract vividly
    final thickness = elevated ? (28.0 + 8.0 * s) : (26.0 + 8.0 * s);
    final ior = 1.20 + 0.12 * s;
    final ca = scaleChromatic(s, elevated ? 0.022 : 0.030, elevated ? 0.068 : 0.090);

    if (t.isDark) {
      return LiquidGlassSettings(
        glassColor: const Color(0xFFFFFFFF).withValues(alpha: elevated ? 0.18 : 0.065),
        blur: elevated ? 1.85 : 1.05,
        blurWeight: 2.5,
        frost: elevated ? 12.5 : 6.5,
        frostOpacity: elevated ? 0.72 : 0.18,
        frostClamp: -0.45,
        frostWeight: 0.5,
        thickness: thickness,
        refractiveIndex: ior,
        lensModel: GlassLensModel.paraxial,
        chromaticAberration: ca,
        saturation: elevated ? 1.36 : 1.42,
        lightAngle: 0.75 * math.pi,
        lightIntensity: 0.18,
        ambientStrength: 0.035,
        ambientRim: 0.0,
        fresnelStrength: 0.30,
        edgeAbsorption: 0.032,
        rimShade: elevated ? 0.62 : 0.48,
        rimShadeEnds: 0.0,
        rimLight: 1.00,
        bodyShade: elevated ? 0.32 : 0.12,
        specularSharpness: GlassSpecularSharpness.medium,
        shadow: const [],
      );
    }

    return LiquidGlassSettings(
      glassColor: const Color(0xFFFBFBFF).withValues(alpha: elevated ? 0.38 : 0.16),
      blur: elevated ? 1.85 : 1.15,
      blurWeight: 0.8,
      frost: elevated ? 12.5 : 6.5,
      frostOpacity: elevated ? 0.68 : 0.16,
      frostClamp: 0.40,
      frostWeight: 2.0,
      thickness: thickness,
      refractiveIndex: ior,
      lensModel: GlassLensModel.paraxial,
      chromaticAberration: ca,
      saturation: elevated ? 1.42 : 1.46,
      lightAngle: 0.75 * math.pi,
      lightIntensity: 0.16,
      ambientStrength: 0.025,
      ambientRim: 0.0,
      fresnelStrength: 0.30,
      whitenStrength: elevated ? 0.09 : 0.045,
      whitenGated: true,
      edgeAbsorption: 0.028,
      rimShade: elevated ? 0.56 : 0.48,
      rimShadeEnds: 0.18,
      rimLight: 0.98,
      bodyShade: 0.0,
      specularSharpness: GlassSpecularSharpness.medium,
      shadow: [
        BoxShadow(
          color: const Color(0x0E0A1424),
          blurRadius: elevated ? 16 : 12,
          offset: Offset(0, elevated ? 5 : 4),
        ),
      ],
    );
  }

  /// Apple HIG iOS 26/27 floating navigation bar & circular icon cluster Liquid Glass:
  /// - Crystal-airy Light glass (`#FBFBFF @ 0.32` + `whitenGated: true`) & neutral obsidian Dark glass
  ///   (`#FFFFFF @ 0.13` + `bodyShade: 0.26`) with calibrated `frostOpacity` (`0.44 / 0.50`) so
  ///   scrolled chat bubbles & cards refract clearly through curved bevels.
  /// - Unified 135° directional lighting + native iOS 27 `rimShade` bubble edge (zero `ambientRim` plastic ring).
  static LiquidGlassSettings navBarSettings(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    double opticalStrength = defaultOpticalStrength,
  }) {
    if (tier == GrassBagGlassTier.solid) {
      return surfaceSettings(t, tier, opticalStrength: opticalStrength);
    }
    if (tier == GrassBagGlassTier.frosted) {
      const blurSigma = kIsWeb ? 9.5 : 12.0;
      if (t.isDark) {
        return LiquidGlassSettings(
          glassColor: Color.lerp(t.cardSolid, const Color(0xFF1B2332), 0.5)!
              .withValues(alpha: 0.64),
          blur: blurSigma,
          frost: 0.0,
          frostOpacity: 0.0,
          thickness: 1.0,
          refractiveIndex: 1.01,
          lensModel: GlassLensModel.paraxial,
          chromaticAberration: 0.0,
          saturation: 1.0,
          lightAngle: 0.75 * math.pi,
          lightIntensity: 0.0,
          ambientStrength: 0.07,
          ambientRim: 0.0,
          fresnelStrength: 0.22,
          edgeAbsorption: 0.015,
          rimShade: 0.0,
          rimLight: 0.0,
          bodyShade: 0.05,
          specularSharpness: GlassSpecularSharpness.medium,
          shadow: const [],
        );
      }
      return LiquidGlassSettings(
        glassColor: const Color(0xFFFBFBFF).withValues(alpha: 0.66),
        blur: blurSigma,
        frost: 0.0,
        frostOpacity: 0.0,
        thickness: 1.0,
        refractiveIndex: 1.01,
        lensModel: GlassLensModel.paraxial,
        chromaticAberration: 0.0,
        saturation: 1.08,
        lightAngle: 0.75 * math.pi,
        lightIntensity: 0.0,
        ambientStrength: 0.05,
        ambientRim: 0.0,
        fresnelStrength: 0.22,
        whitenStrength: 0.10,
        whitenGated: true,
        edgeAbsorption: 0.014,
        rimShade: 0.0,
        rimLight: 0.0,
        bodyShade: 0.0,
        specularSharpness: GlassSpecularSharpness.medium,
        shadow: const [
          BoxShadow(
            color: Color(0x0A0A1424),
            blurRadius: 3,
            offset: Offset(0, 1),
          ),
          BoxShadow(
            color: Color(0x100A1424),
            blurRadius: 12,
            offset: Offset(0, 4),
          ),
        ],
      );
    }

    if (kIsWeb) {
      final s = opticalStrength.clamp(0.0, 1.0);
      final thickness = 22.0 + 8.0 * s;
      final ior = 1.22 + 0.10 * s;
      if (t.isDark) {
        return LiquidGlassSettings(
          glassColor: const Color(0xFFFFFFFF).withValues(alpha: 0.15),
          blur: 8.0,
          frost: 0.0,
          frostOpacity: 0.0,
          thickness: thickness,
          refractiveIndex: ior,
          lensModel: GlassLensModel.paraxial,
          chromaticAberration: 0.0,
          saturation: 1.48,
          lightAngle: 0.75 * math.pi,
          lightIntensity: 0.18,
          ambientStrength: 0.04,
          ambientRim: 0.0,
          fresnelStrength: 0.36,
          edgeAbsorption: 0.044,
          rimShade: 0.70,
          rimShadeEnds: 0.0,
          rimLight: 0.98,
          bodyShade: 0.22,
          specularSharpness: GlassSpecularSharpness.medium,
          shadow: const [],
        );
      }
      return LiquidGlassSettings(
        glassColor: const Color(0xFFFBFBFF).withValues(alpha: 0.32),
        blur: 8.0,
        frost: 0.0,
        frostOpacity: 0.0,
        thickness: thickness,
        refractiveIndex: ior,
        lensModel: GlassLensModel.paraxial,
        chromaticAberration: 0.0,
        saturation: 1.50,
        lightAngle: 0.75 * math.pi,
        lightIntensity: 0.15,
        ambientStrength: 0.03,
        ambientRim: 0.0,
        fresnelStrength: 0.38,
        whitenStrength: 0.07,
        whitenGated: true,
        edgeAbsorption: 0.044,
        rimShade: 0.64,
        rimShadeEnds: 0.20,
        rimLight: 0.94,
        bodyShade: 0.0,
        specularSharpness: GlassSpecularSharpness.medium,
        shadow: const [
          BoxShadow(
            color: Color(0x0A0A1424),
            blurRadius: 3,
            offset: Offset(0, 1),
          ),
          BoxShadow(
            color: Color(0x100A1424),
            blurRadius: 12,
            offset: Offset(0, 4),
          ),
        ],
      );
    }

    final s = opticalStrength.clamp(0.0, 1.0);
    final thickness = 26.0 + 10.0 * s;
    final ior = 1.20 + 0.12 * s;
    final ca = scaleChromatic(s, 0.028, 0.085);

    if (t.isDark) {
      // Apple HIG Regular Liquid Glass for text-overlapping floating navigation bars:
      // velvety frost + dark luminance compression (`bodyShade: 0.30`, `frostClamp: -0.45`)
      // dissolves scrolled glyphs behind the title pill while keeping curved edge refraction crisp.
      return LiquidGlassSettings(
        glassColor: const Color(0xFFFFFFFF).withValues(alpha: 0.15),
        blur: 1.85,
        blurWeight: 2.5,
        frost: 12.0,
        frostOpacity: 0.66,
        frostClamp: -0.45,
        frostWeight: 0.5,
        thickness: thickness,
        refractiveIndex: ior,
        lensModel: GlassLensModel.paraxial,
        chromaticAberration: ca,
        saturation: 1.38,
        lightAngle: 0.75 * math.pi,
        lightIntensity: 0.18,
        ambientStrength: 0.035,
        ambientRim: 0.0,
        fresnelStrength: 0.31,
        edgeAbsorption: 0.032,
        rimShade: 0.64,
        rimShadeEnds: 0.0,
        rimLight: 1.00,
        bodyShade: 0.30,
        specularSharpness: GlassSpecularSharpness.medium,
        shadow: const [],
      );
    }

    return LiquidGlassSettings(
      glassColor: const Color(0xFFFBFBFF).withValues(alpha: 0.34),
      blur: 1.85,
      blurWeight: 0.8,
      frost: 12.0,
      frostOpacity: 0.62,
      frostClamp: 0.40,
      frostWeight: 2.0,
      thickness: thickness,
      refractiveIndex: ior,
      lensModel: GlassLensModel.paraxial,
      chromaticAberration: ca,
      saturation: 1.44,
      lightAngle: 0.75 * math.pi,
      lightIntensity: 0.16,
      ambientStrength: 0.025,
      ambientRim: 0.0,
      fresnelStrength: 0.30,
      whitenStrength: 0.085,
      whitenGated: true,
      edgeAbsorption: 0.028,
      rimShade: 0.56,
      rimShadeEnds: 0.18,
      rimLight: 0.98,
      bodyShade: 0.0,
      specularSharpness: GlassSpecularSharpness.medium,
      shadow: const [
        BoxShadow(
          color: Color(0x0A0A1424),
          blurRadius: 3,
          offset: Offset(0, 1),
        ),
        BoxShadow(
          color: Color(0x100A1424),
          blurRadius: 12,
          offset: Offset(0, 4),
        ),
      ],
    );
  }

  /// High-legibility Apple iOS 26/27 `.regular` overlay platter Liquid Glass for modal sheets,
  /// '+' deck, alert dialogs, context menus, toasts & phone drawer:
  /// - High `frostOpacity` (`0.93–1.0`, matching native `GlassSheetDefaults` / `isOverlayPlatter: true`)
  ///   so sharp background code/prose never ghosts behind modal text while curved paraxial outer rims
  ///   refract background hues cleanly.
  static LiquidGlassSettings sheetSettings(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    bool isDialog = false,
    double opticalStrength = defaultOpticalStrength,
  }) {
    final base = surfaceSettings(
      t,
      tier,
      elevated: true,
      opticalStrength: opticalStrength,
    );
    if (tier == GrassBagGlassTier.solid) {
      return base;
    }
    if (tier != GrassBagGlassTier.liquid) {
      return base.copyWith(
        glassColor: t.isDark
            ? Color.lerp(t.cardSolid, const Color(0xFF19202D), 0.5)!
                .withValues(alpha: isDialog ? 0.88 : 0.82)
            : const Color(0xFFFBFBFF).withValues(alpha: isDialog ? 0.88 : 0.82),
        blur: kIsWeb ? 11.0 : (isDialog ? 16.0 : 14.0),
        frost: 0.0,
        frostOpacity: 0.0,
        thickness: 1.0,
        refractiveIndex: 1.01,
        lensModel: GlassLensModel.paraxial,
        saturation: 1.0,
        lightAngle: 0.75 * math.pi,
        lightIntensity: 0.0,
        ambientStrength: t.isDark ? 0.07 : 0.05,
        fresnelStrength: 0.22,
        rimLight: 0.0,
        rimShade: 0.0,
        ambientRim: 0.0,
        chromaticAberration: 0.0,
        bodyShade: t.isDark ? 0.04 : 0.0,
      );
    }
    if (kIsWeb) {
      final s = opticalStrength.clamp(0.0, 1.0);
      return base.copyWith(
        glassColor: t.isDark
            ? Color.lerp(t.cardSolid, const Color(0xFF1A2230), 0.45)!
                .withValues(alpha: isDialog ? 0.64 : 0.54)
            : const Color(0xFFFBFBFF).withValues(alpha: isDialog ? 0.68 : 0.58),
        blur: isDialog ? 11.5 : 10.5,
        frost: 0.0,
        frostOpacity: 0.0,
        thickness: isDialog ? (22.0 + 6.0 * s) : (24.0 + 6.0 * s),
        refractiveIndex: isDialog ? (1.19 + 0.08 * s) : (1.20 + 0.08 * s),
        lensModel: GlassLensModel.paraxial,
        chromaticAberration: 0.0,
        saturation: t.isDark ? 1.40 : 1.54,
        bodyShade: t.isDark ? (isDialog ? 0.20 : 0.24) : 0.0,
        whitenStrength: t.isDark ? 0.0 : (isDialog ? 0.02 : 0.05),
        whitenGated: true,
        lightAngle: 0.75 * math.pi,
        lightIntensity: t.isDark ? 0.14 : 0.13,
        ambientStrength: 0.04,
        ambientRim: 0.0,
        fresnelStrength: 0.34,
        edgeAbsorption: 0.040,
        rimLight: isDialog ? (t.isDark ? 0.92 : 0.88) : (t.isDark ? 0.96 : 0.92),
        rimShade: t.isDark ? 0.68 : 0.60,
        rimShadeEnds: t.isDark ? 0.0 : 0.20,
        specularSharpness: GlassSpecularSharpness.soft,
        shadow: t.isDark
            ? const []
            : const [
                BoxShadow(
                  color: Color(0x140A1424),
                  blurRadius: 22,
                  offset: Offset(0, 8),
                ),
              ],
      );
    }
    final s = opticalStrength.clamp(0.0, 1.0);
    final ca = scaleChromatic(s, isDialog ? 0.014 : 0.018, isDialog ? 0.042 : 0.055);
    return base.copyWith(
      glassColor: t.isDark
          ? Color.lerp(t.cardSolid, const Color(0xFF1A2230), 0.45)!
              .withValues(alpha: isDialog ? 0.58 : 0.48)
          : const Color(0xFFFBFBFF).withValues(alpha: isDialog ? 0.62 : 0.50),
      blur: isDialog ? 1.5 : 1.15,
      blurWeight: t.isDark ? 2.5 : 0.8,
      frost: isDialog ? 15.5 : 14.0,
      frostOpacity: isDialog ? 1.0 : (t.isDark ? 0.94 : 0.92),
      frostClamp: t.isDark ? -0.45 : 0.40,
      frostWeight: t.isDark ? 0.5 : 2.0,
      thickness: isDialog ? (28.0 + 6.0 * s) : (30.0 + 8.0 * s),
      refractiveIndex: isDialog ? (1.19 + 0.08 * s) : (1.20 + 0.10 * s),
      lensModel: GlassLensModel.paraxial,
      chromaticAberration: ca,
      saturation: t.isDark ? 1.38 : 1.72,
      bodyShade: t.isDark ? (isDialog ? 0.24 : 0.28) : 0.0,
      whitenStrength: t.isDark ? 0.0 : (isDialog ? 0.0 : 0.04),
      whitenGated: true,
      lightAngle: 0.75 * math.pi,
      lightIntensity: t.isDark ? 0.13 : 0.12,
      ambientStrength: 0.03,
      ambientRim: 0.0,
      fresnelStrength: 0.22,
      edgeAbsorption: 0.034,
      rimLight: isDialog ? (t.isDark ? 0.92 : 0.88) : (t.isDark ? 0.96 : 0.92),
      rimShade: t.isDark ? 0.72 : 0.62,
      rimShadeEnds: t.isDark ? 0.0 : 0.20,
      specularSharpness: GlassSpecularSharpness.soft,
      shadow: t.isDark
          ? const []
          : const [
              BoxShadow(
                color: Color(0x140A1424),
                blurRadius: 22,
                offset: Offset(0, 8),
              ),
            ],
    );
  }

  /// Optical crystal prism lens preset for Appearance Studio interactive showcase —
  /// crisp paraxial refraction + subtle jewel dispersion without RGB triple-ghosting.
  static LiquidGlassSettings prismLensSettings(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    double opticalStrength = defaultOpticalStrength,
  }) {
    if (tier != GrassBagGlassTier.liquid) {
      return surfaceSettings(t, tier, opticalStrength: opticalStrength);
    }
    if (kIsWeb) {
      final s = opticalStrength.clamp(0.0, 1.0);
      return LiquidGlassSettings(
        glassColor: t.isDark
            ? const Color(0xFFFFFFFF).withValues(alpha: 0.10)
            : const Color(0xFFFBFBFF).withValues(alpha: 0.16),
        blur: 5.0,
        frost: 0.0,
        frostOpacity: 0.0,
        thickness: 26.0 + 10.0 * s,
        refractiveIndex: 1.24 + 0.14 * s,
        lensModel: GlassLensModel.paraxial,
        chromaticAberration: 0.0,
        saturation: t.isDark ? 1.54 : 1.72,
        lightAngle: 0.75 * math.pi,
        lightIntensity: 0.22,
        ambientStrength: 0.04,
        ambientRim: 0.0,
        fresnelStrength: 0.48,
        edgeAbsorption: 0.042,
        rimShade: t.isDark ? 0.65 : 0.56,
        rimShadeEnds: t.isDark ? 0.0 : 0.20,
        rimLight: 1.0,
        bodyShade: t.isDark ? 0.14 : 0.0,
        specularSharpness: GlassSpecularSharpness.medium,
        shadow: const [],
      );
    }
    final s = opticalStrength.clamp(0.0, 1.0);
    return LiquidGlassSettings(
      glassColor: t.isDark
          ? const Color(0xFFFFFFFF).withValues(alpha: 0.09)
          : const Color(0xFFFBFBFF).withValues(alpha: 0.14),
      blur: 0.40,
      frost: 0.0,
      frostOpacity: 0.0,
      thickness: 28.0 + 14.0 * s,
      refractiveIndex: 1.22 + 0.18 * s,
      lensModel: GlassLensModel.paraxial,
      chromaticAberration: scaleChromatic(s, 0.052, 0.20),
      saturation: t.isDark ? 1.50 : 1.82,
      lightAngle: 0.75 * math.pi,
      lightIntensity: 0.16,
      ambientStrength: 0.04,
      ambientRim: 0.0,
      fresnelStrength: 0.26,
      edgeAbsorption: 0.030,
      rimShade: t.isDark ? 0.65 : 0.56,
      rimShadeEnds: t.isDark ? 0.0 : 0.20,
      rimLight: 0.98,
      bodyShade: t.isDark ? 0.14 : 0.0,
      specularSharpness: GlassSpecularSharpness.medium,
      shadow: const [],
    );
  }

  /// Global [GlassThemeData] wired into [LiquidGlassWidgets.wrap].
  /// Intentionally leaves [GlassThemeVariant.quality] as `null` in liquid mode so
  /// `liquid_glass_widgets` routes premium/standard per widget class cleanly (zero freezes!).
  static GlassThemeData themeDataFor(
    GrassBagTokens lightTokens,
    GrassBagTokens darkTokens,
    GrassBagGlassTier tier, {
    double opticalStrength = defaultOpticalStrength,
  }) {
    if (tier == GrassBagGlassTier.solid) {
      return const GlassThemeData(
        style: GlassStyle.ios27,
        light: GlassThemeVariant.minimalLight,
        dark: GlassThemeVariant.minimalDark,
      );
    }

    final isFrosted = tier == GrassBagGlassTier.frosted;
    final s = opticalStrength.clamp(0.0, 1.0);
    final lightSurf = surfaceSettings(
      lightTokens,
      tier,
      opticalStrength: s,
    );
    final darkSurf = surfaceSettings(
      darkTokens,
      tier,
      opticalStrength: s,
    );
    final indicatorTheme = isFrosted
        ? null
        : GlassThemeSettings(
            lensModel: GlassLensModel.paraxial,
            refractiveIndex: 1.17 + 0.09 * s,
            chromaticAberration: scaleChromatic(s, 0.024, 0.08),
            lightIntensity: 0.0,
            ambientStrength: 0.0,
            fresnelStrength: 0.0,
            rimLight: 0.96,
            rimShade: 0.48,
          );

    return GlassThemeData(
      style: GlassStyle.ios27,
      light: GlassThemeVariant.ios27Light.copyWith(
        settings: GlassThemeSettings.ios27Light.copyWith(
          glassColor: lightSurf.glassColor,
          blur: lightSurf.blur,
          blurWeight: lightSurf.blurWeight,
          frost: lightSurf.frost,
          frostOpacity: lightSurf.frostOpacity,
          frostClamp: lightSurf.frostClamp,
          frostWeight: lightSurf.frostWeight,
          thickness: lightSurf.thickness,
          refractiveIndex: lightSurf.refractiveIndex,
          lensModel: lightSurf.lensModel,
          chromaticAberration: lightSurf.chromaticAberration,
          saturation: lightSurf.saturation,
          lightAngle: lightSurf.lightAngle,
          lightIntensity: lightSurf.lightIntensity,
          ambientStrength: lightSurf.ambientStrength,
          fresnelStrength: lightSurf.fresnelStrength,
          edgeAbsorption: lightSurf.edgeAbsorption,
          rimShade: lightSurf.rimShade,
          rimLight: lightSurf.rimLight,
          bodyShade: lightSurf.bodyShade,
          shadow: lightSurf.shadow,
        ),
        indicatorSettings: indicatorTheme,
        glowColors: GlassGlowColors(
          primary: lightTokens.primaryHi.withValues(alpha: 0.14),
          secondary: lightTokens.dusk.withValues(alpha: 0.12),
          success: lightTokens.ok.withValues(alpha: 0.14),
          warning: lightTokens.warn.withValues(alpha: 0.14),
          danger: lightTokens.err.withValues(alpha: 0.14),
          info: lightTokens.primary.withValues(alpha: 0.14),
          pressLight: Colors.white.withValues(alpha: 0.82),
          glowBlurRadius: 6.0,
          glowSpreadRadius: 0.0,
          glowOpacity: 0.55,
        ),
      ),
      dark: GlassThemeVariant.ios27Dark.copyWith(
        settings: GlassThemeSettings.ios27Dark.copyWith(
          glassColor: darkSurf.glassColor,
          blur: darkSurf.blur,
          blurWeight: darkSurf.blurWeight,
          frost: darkSurf.frost,
          frostOpacity: darkSurf.frostOpacity,
          frostClamp: darkSurf.frostClamp,
          frostWeight: darkSurf.frostWeight,
          thickness: darkSurf.thickness,
          refractiveIndex: darkSurf.refractiveIndex,
          lensModel: darkSurf.lensModel,
          chromaticAberration: darkSurf.chromaticAberration,
          saturation: darkSurf.saturation,
          lightAngle: darkSurf.lightAngle,
          lightIntensity: darkSurf.lightIntensity,
          ambientStrength: darkSurf.ambientStrength,
          fresnelStrength: darkSurf.fresnelStrength,
          edgeAbsorption: darkSurf.edgeAbsorption,
          rimShade: darkSurf.rimShade,
          rimLight: darkSurf.rimLight,
          bodyShade: darkSurf.bodyShade,
          shadow: const [],
        ),
        indicatorSettings: indicatorTheme,
        glowColors: GlassGlowColors(
          primary: darkTokens.primaryHi.withValues(alpha: 0.16),
          secondary: darkTokens.dusk.withValues(alpha: 0.14),
          success: darkTokens.ok.withValues(alpha: 0.15),
          warning: darkTokens.warn.withValues(alpha: 0.15),
          danger: darkTokens.err.withValues(alpha: 0.15),
          info: darkTokens.primaryHi.withValues(alpha: 0.15),
          pressLight: Colors.white.withValues(alpha: 0.66),
          glowBlurRadius: 6.0,
          glowSpreadRadius: 0.0,
          glowOpacity: 0.48,
        ),
      ),
    );
  }
}

/// Explicit inherited scope carrying the active [GrassBagGlassTier] and user-tuned
/// [opticalStrength] (`0.0..1.0`) so every Liquid Glass surface, button, sheet, menu,
/// and interactive droplet lens updates live globally!
class GrassBagGlassTierScope extends InheritedWidget {
  const GrassBagGlassTierScope({
    super.key,
    required this.tier,
    this.opticalStrength = GrassBagGlassConfig.defaultOpticalStrength,
    this.thermalLevel = 0,
    required super.child,
  });

  final GrassBagGlassTier tier;
  final double opticalStrength;

  // Levels 0 and 1 both use liquid. Notify dependent surfaces when only the
  // sampling budget changes, including when power saving is switched off.
  final int thermalLevel;

  static GrassBagGlassTier? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<GrassBagGlassTierScope>()
        ?.tier;
  }

  static double opticalStrengthOf(BuildContext context) {
    final v = context
        .dependOnInheritedWidgetOfExactType<GrassBagGlassTierScope>()
        ?.opticalStrength;
    return (v ?? GrassBagGlassConfig.defaultOpticalStrength).clamp(0.0, 1.0);
  }

  @override
  bool updateShouldNotify(GrassBagGlassTierScope oldWidget) =>
      oldWidget.tier != tier ||
      oldWidget.opticalStrength != opticalStrength ||
      oldWidget.thermalLevel != thermalLevel;
}

/// Resolves the ambient Liquid Glass optical refraction/dispersion strength (`0.0..1.0`)
/// from [GrassBagGlassTierScope].
double resolveAmbientGlassOpticalStrength(BuildContext context) =>
    GrassBagGlassTierScope.opticalStrengthOf(context);

/// Resolves the effective [GrassBagGlassTier], cleanly routing OS High Contrast /
/// Reduce Transparency to [GrassBagGlassTier.solid] BEFORE `AdaptiveGlass` runs its
/// white-washing dark-mode fallback slab.
GrassBagGlassTier resolveEffectiveGlassTier(
  BuildContext context,
  GrassBagGlassTier requested,
) {
  // Subscribe to GrassBagGlassTierScope so thermal tier step-downs (liquid -> frosted -> solid)
  // immediately rebuild every floating chrome surface even when the parent widget passes a
  // constant or preference-level `tier`.
  GrassBagGlassTierScope.maybeOf(context);
  if (MediaQuery.highContrastOf(context) ||
      GlassAccessibilityData.of(context).reduceTransparency) {
    return GrassBagGlassTier.solid;
  }
  return GrassBagGlassConfig.applyThermalRelief(requested);
}

/// Resolves the ambient [GrassBagGlassTier] from [GrassBagGlassTierScope] (or falls back
/// to [GlassTheme] in isolated test trees) so content-layer crystal cards, sheet wells,
/// and controls stay harmonized across `liquid`, `frosted`, and `solid` tiers.
GrassBagGlassTier resolveAmbientGlassTier(BuildContext context) {
  if (MediaQuery.highContrastOf(context) ||
      GlassAccessibilityData.of(context).reduceTransparency) {
    return GrassBagGlassTier.solid;
  }
  final scoped = GrassBagGlassTierScope.maybeOf(context);
  if (scoped != null) {
    return GrassBagGlassConfig.applyThermalRelief(scoped);
  }
  final glassTheme = GlassTheme.maybeOf(context)?.data;
  final inferred = glassTheme?.light.quality == GlassQuality.minimal
      ? GrassBagGlassTier.solid
      : ((glassTheme?.light.settings?.thickness ?? 32.0) <= 4.0
          ? GrassBagGlassTier.frosted
          : GrassBagGlassTier.liquid);
  return GrassBagGlassConfig.applyThermalRelief(inferred);
}

bool _isInsideRefractiveGlass(BuildContext context) =>
    (context.dependOnInheritedWidgetOfExactType<InheritedLiquidGlass>()?.avoidsRefraction ??
        false) ||
    KyantGlassAncestorScope.isInside(context);

/// Zero-shader 135° Fresnel specular glass rim painter matching GrassBag's global
/// `0.75 * pi` light source: bright luminous top-left catchlight, subtle prismatic
/// accent shimmer along the mid-bevel, clean shadow waist, and delicate opposite-edge
/// counter-glint — zero `BackdropFilter`, zero `saveLayer`, 100% 120Hz scroll-safe!
class GrassBagFresnelRimPainter extends CustomPainter {
  const GrassBagFresnelRimPainter({
    required this.isDark,
    this.borderRadius = 24.0,
    this.customBorderRadius,
    this.isPill = false,
    this.isCircle = false,
    this.useCircularRRect = false,
    this.accent,
    this.tinted = false,
    this.innerWell = false,
    this.frosted = false,
    this.paintTopSheen = true,
    this.strokeWidth,
  });

  final bool isDark;
  final double borderRadius;
  final BorderRadius? customBorderRadius;
  final bool isPill;
  final bool isCircle;
  final bool useCircularRRect;
  final Color? accent;
  final bool tinted;
  final bool innerWell;
  final bool frosted;
  final bool paintTopSheen;
  final double? strokeWidth;

  static final Map<Object, Path> _pathCache = <Object, Path>{};

  static Path cachedPathFor({
    required Size size,
    required Rect targetRect,
    double inset = 0.0,
    bool isCircle = false,
    bool isPill = false,
    bool useCircularRRect = false,
    double borderRadius = 24.0,
    BorderRadius? customBorderRadius,
  }) {
    final key = (
      (size.width * 64).round(),
      (size.height * 64).round(),
      isCircle,
      isPill,
      useCircularRRect,
      borderRadius,
      customBorderRadius,
      (inset * 100).round(),
    );
    final hit = _pathCache.remove(key);
    if (hit != null) {
      _pathCache[key] = hit;
      return hit;
    }
    final ShapeBorder shape;
    if (isCircle) {
      shape = const CircleBorder();
    } else if (isPill || borderRadius >= 900) {
      shape = const StadiumBorder();
    } else if (customBorderRadius != null) {
      final br = customBorderRadius;
      Radius shrink(Radius r) => Radius.elliptical(
            math.max(0.0, r.x - inset),
            math.max(0.0, r.y - inset),
          );
      final shrunk = BorderRadius.only(
        topLeft: shrink(br.topLeft),
        topRight: shrink(br.topRight),
        bottomLeft: shrink(br.bottomLeft),
        bottomRight: shrink(br.bottomRight),
      );
      shape = useCircularRRect
          ? RoundedRectangleBorder(borderRadius: shrunk)
          : RoundedSuperellipseBorder(borderRadius: shrunk);
    } else {
      final r = BorderRadius.circular(math.max(0.0, borderRadius - inset));
      shape = useCircularRRect
          ? RoundedRectangleBorder(borderRadius: r)
          : RoundedSuperellipseBorder(borderRadius: r);
    }
    final built = shape.getOuterPath(targetRect);
    if (_pathCache.length >= 256) {
      _pathCache.remove(_pathCache.keys.first);
    }
    _pathCache[key] = built;
    return built;
  }

  /// Centered square of side `(w + h) / 2` so `Alignment.topLeft -> Alignment.bottomRight`
  /// preserves a true 45° (135°) optical Fresnel angle across wide pills while landing
  /// `t = 0.0` precisely at `(0, 0)` and `t = 1.0` precisely at `(w, h)`.
  static Rect _trueDiagonalBox(Rect rect) {
    final side = (rect.width + rect.height) * 0.5;
    return Rect.fromCenter(center: rect.center, width: side, height: side);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0.5 || size.height <= 0.5) return;
    final rect = Offset.zero & size;
    final diagonalRect = _trueDiagonalBox(rect);
    final sw = strokeWidth ?? (tinted ? 0.65 : 0.55);
    final halfSw = sw * 0.5;
    final insetRect = rect.deflate(halfSw);
    final isCapsuleShape = !isCircle && (isPill || borderRadius >= 900);
    final maxR = math.max(0.0, insetRect.shortestSide * 0.5);

    // 0. Optional top specular kiss (strictly opt-in via `paintTopSheen: true`; disabled on Layer-1 cards)
    if (paintTopSheen && !frosted && !innerWell) {
      final sheenAlpha = tinted
          ? (isDark ? 0.06 : 0.11)
          : (isDark ? 0.020 : 0.06);
      final sheenHeight = math.min(size.height * 0.16, 14.0);
      final sheenRect = Rect.fromLTWH(0, 0, size.width, sheenHeight);
      canvas.save();
      if (isCircle) {
        canvas.clipPath(Path()..addOval(rect));
      } else if (isCapsuleShape || useCircularRRect) {
        final r = isCapsuleShape
            ? Radius.circular(size.shortestSide * 0.5)
            : Radius.circular(borderRadius.clamp(0.0, size.shortestSide * 0.5));
        canvas.clipRRect(
          customBorderRadius != null && !isCapsuleShape
              ? customBorderRadius!.toRRect(rect)
              : RRect.fromRectAndRadius(rect, r),
        );
      } else {
        final br = customBorderRadius ?? BorderRadius.circular(borderRadius);
        canvas.clipRSuperellipse(RSuperellipse.fromRectAndCorners(
          rect,
          topLeft: br.topLeft,
          topRight: br.topRight,
          bottomRight: br.bottomRight,
          bottomLeft: br.bottomLeft,
        ));
      }
      canvas.drawRect(
        sheenRect,
        Paint()
          ..blendMode = isDark ? BlendMode.plus : BlendMode.screen
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Colors.white.withValues(alpha: sheenAlpha),
              Colors.white.withValues(alpha: sheenAlpha * 0.20),
              Colors.transparent,
            ],
            stops: const [0.0, 0.42, 1.0],
          ).createShader(sheenRect),
      );
      canvas.restore();
    }

    // Whisper-fine 135° Apple iOS 26/27 neutral crystal specular rim at EXACT floating-point bounds
    // (0.00px synchronization with underlying DecoratedBox / ClipRSuperellipse, zero rainbow wireframes!):
    final rawAccent = accent ?? Colors.white;
    final hsl = HSLColor.fromColor(rawAccent);
    final isMonochrome = hsl.saturation < 0.08;
    final prismAccent = isMonochrome ? Colors.white : rawAccent;
    final List<Color> rimColors;
    final BlendMode rimBlend;
    if (tinted) {
      rimBlend = isDark ? BlendMode.plus : BlendMode.screen;
      rimColors = [
        Colors.white.withValues(alpha: isDark ? 0.18 : 0.32),
        Color.lerp(Colors.white, prismAccent, 0.14)!.withValues(alpha: isDark ? 0.08 : 0.13),
        Colors.white.withValues(alpha: 0.008),
        Colors.white.withValues(alpha: 0.010),
        Colors.white.withValues(alpha: isDark ? 0.045 : 0.08),
        Colors.white.withValues(alpha: isDark ? 0.10 : 0.16),
      ];
    } else if (isDark) {
      rimBlend = BlendMode.plus;
      final peak = frosted ? 0.056 : (innerWell ? 0.048 : 0.062);
      final bounce = frosted ? 0.022 : (innerWell ? 0.018 : 0.028);
      rimColors = [
        Colors.white.withValues(alpha: peak),
        Color.lerp(Colors.white, prismAccent, 0.12)!.withValues(alpha: frosted ? 0.022 : (innerWell ? 0.020 : 0.030)),
        Colors.white.withValues(alpha: 0.006),
        Colors.white.withValues(alpha: 0.008),
        Colors.white.withValues(alpha: frosted ? 0.014 : 0.018),
        Colors.white.withValues(alpha: bounce),
      ];
    } else {
      rimBlend = BlendMode.srcOver;
      final peak = frosted ? 0.24 : (innerWell ? 0.22 : 0.26);
      final bounce = frosted ? 0.11 : (innerWell ? 0.10 : 0.13);
      final waist = innerWell ? const Color(0x060E1E32) : const Color(0x0A0E1E32);
      rimColors = [
        Colors.white.withValues(alpha: peak),
        Colors.white.withValues(alpha: frosted ? 0.14 : (innerWell ? 0.12 : 0.15)),
        waist,
        waist,
        Colors.white.withValues(alpha: frosted ? 0.09 : (innerWell ? 0.07 : 0.10)),
        Colors.white.withValues(alpha: bounce),
      ];
    }

    final rimPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = sw
      ..blendMode = rimBlend
      ..shader = LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: rimColors,
        stops: const [0.0, 0.20, 0.44, 0.68, 0.86, 1.0],
      ).createShader(diagonalRect);

    if (isCircle) {
      canvas.drawOval(insetRect, rimPaint);
    } else if (isCapsuleShape) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(insetRect, Radius.circular(maxR)),
        rimPaint,
      );
    } else if (customBorderRadius != null) {
      Radius shrink(Radius r) => Radius.elliptical(
            (r.x - halfSw).clamp(0.0, maxR),
            (r.y - halfSw).clamp(0.0, maxR),
          );
      final tl = shrink(customBorderRadius!.topLeft);
      final tr = shrink(customBorderRadius!.topRight);
      final br = shrink(customBorderRadius!.bottomRight);
      final bl = shrink(customBorderRadius!.bottomLeft);
      if (useCircularRRect) {
        canvas.drawRRect(
          RRect.fromRectAndCorners(
            insetRect,
            topLeft: tl,
            topRight: tr,
            bottomRight: br,
            bottomLeft: bl,
          ),
          rimPaint,
        );
      } else {
        canvas.drawRSuperellipse(
          RSuperellipse.fromRectAndCorners(
            insetRect,
            topLeft: tl,
            topRight: tr,
            bottomRight: br,
            bottomLeft: bl,
          ),
          rimPaint,
        );
      }
    } else {
      final r = Radius.circular((borderRadius - halfSw).clamp(0.0, maxR));
      if (useCircularRRect) {
        canvas.drawRRect(RRect.fromRectAndRadius(insetRect, r), rimPaint);
      } else {
        canvas.drawRSuperellipse(RSuperellipse.fromRectAndRadius(insetRect, r), rimPaint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant GrassBagFresnelRimPainter old) =>
      old.isDark != isDark ||
      old.borderRadius != borderRadius ||
      old.customBorderRadius != customBorderRadius ||
      old.isPill != isPill ||
      old.isCircle != isCircle ||
      old.useCircularRRect != useCircularRRect ||
      old.accent != accent ||
      old.tinted != tinted ||
      old.innerWell != innerWell ||
      old.frosted != frosted ||
      old.paintTopSheen != paintTopSheen ||
      old.strokeWidth != strokeWidth;
}

/// Zero-shader Kyant0-inspired `InteractiveHighlight`: tracks fingertip position passively
/// (via `Listener`, never competing in the gesture arena!) and paints a smooth spring-eased
/// additive radial spotlight + local curved-bevel rim flare directly inside the glass shape.
/// Zero `setState` during pointer movement and zero paint cost when at rest (`alpha == 0`).
class GrassBagInteractiveHighlight extends StatefulWidget {
  const GrassBagInteractiveHighlight({
    super.key,
    required this.child,
    this.borderRadius = 16.0,
    this.isPill = false,
    this.isCircle = false,
    this.accent,
    this.enabled = true,
    this.paintRimStroke = true,
  });

  final Widget child;
  final double borderRadius;
  final bool isPill;
  final bool isCircle;
  final Color? accent;
  final bool enabled;
  final bool paintRimStroke;

  @override
  State<GrassBagInteractiveHighlight> createState() => _GrassBagInteractiveHighlightState();
}

class _GrassBagInteractiveHighlightState extends State<GrassBagInteractiveHighlight>
    with SingleTickerProviderStateMixin {
  AnimationController? _alphaCtrl;
  CurvedAnimation? _alphaAnim;
  ValueNotifier<Offset>? _touchPos;
  Listenable? _repaintListenable;
  int? _activePointerId;
  Offset? _downPos;
  Axis? _scrollableAxis;
  bool _suppressed = false;
  bool _shown = false;
  Timer? _scrollDeferTimer;
  Timer? _quickGlintTimer;

  void _ensureAnim() {
    if (_alphaCtrl != null) return;
    final ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 140),
      reverseDuration: const Duration(milliseconds: 280),
    );
    final anim = CurvedAnimation(
      parent: ctrl,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    final pos = ValueNotifier<Offset>(Offset.zero);
    _alphaCtrl = ctrl;
    _alphaAnim = anim;
    _touchPos = pos;
    _repaintListenable = Listenable.merge([anim, pos]);
    setState(() {});
  }

  @override
  void didUpdateWidget(covariant GrassBagInteractiveHighlight oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled && !widget.enabled) {
      _cancelTimers();
      _activePointerId = null;
      _downPos = null;
      _suppressed = false;
      _shown = false;
      _alphaCtrl?.value = 0.0;
    }
  }

  void _cancelTimers() {
    _scrollDeferTimer?.cancel();
    _scrollDeferTimer = null;
    _quickGlintTimer?.cancel();
    _quickGlintTimer = null;
  }

  @override
  void dispose() {
    _cancelTimers();
    _alphaAnim?.dispose();
    _alphaCtrl?.dispose();
    _touchPos?.dispose();
    super.dispose();
  }

  void _onDown(PointerDownEvent e) {
    if (_activePointerId != null) return;
    _cancelTimers();
    _activePointerId = e.pointer;
    _downPos = e.localPosition;
    _suppressed = false;
    _shown = false;
    final scrollable = Scrollable.maybeOf(context);
    _scrollableAxis =
        scrollable != null ? axisDirectionToAxis(scrollable.axisDirection) : null;
    if (scrollable?.position.isScrollingNotifier.value == true) {
      _suppressed = true;
      return;
    }
    if (_scrollableAxis != null) {
      // Defer lazy AnimationController allocation & setState until kPressTimeout (105ms) so
      // normal scroll initiation NEVER flashes a radial spotlight on cards/rows while scrolling!
      _scrollDeferTimer = Timer(const Duration(milliseconds: 105), () {
        if (!mounted || _suppressed || _activePointerId != e.pointer) return;
        if (Scrollable.maybeOf(context)?.position.isScrollingNotifier.value == true) {
          _suppressed = true;
          return;
        }
        _ensureAnim();
        _touchPos?.value = _downPos ?? e.localPosition;
        _shown = true;
        _alphaCtrl?.forward();
      });
    } else {
      _ensureAnim();
      _touchPos!.value = e.localPosition;
      _shown = true;
      _alphaCtrl?.forward();
    }
  }

  void _onMove(PointerMoveEvent e) {
    if (_activePointerId != e.pointer || _suppressed) return;
    final down = _downPos;
    if (down != null) {
      final delta = e.localPosition - down;
      final scrollAxis = _scrollableAxis;
      final bool draggedAway;
      if (scrollAxis != null) {
        final isVert = scrollAxis == Axis.vertical;
        draggedAway = isVert
            ? (delta.dy.abs() > 6.5 || delta.distance > 12.0)
            : (delta.dx.abs() > 6.5 || delta.distance > 12.0);
      } else {
        // Also cancel on sheet-header swipe-down or drag gestures outside a Scrollable!
        draggedAway = delta.distance > 10.0;
      }
      if (draggedAway) {
        _suppressed = true;
        _scrollDeferTimer?.cancel();
        _scrollDeferTimer = null;
        final ctrl = _alphaCtrl;
        if (ctrl != null && (ctrl.value > 0.0 || ctrl.isAnimating)) {
          ctrl.reverse();
        }
        return;
      }
    }
    _touchPos?.value = e.localPosition;
  }

  void _onUp(PointerUpEvent e) {
    if (_activePointerId != e.pointer) return;
    _activePointerId = null;
    _downPos = null;
    _scrollDeferTimer?.cancel();
    _scrollDeferTimer = null;
    final ctrl = _alphaCtrl;
    if (ctrl == null) return;
    final isScrolling =
        Scrollable.maybeOf(context)?.position.isScrollingNotifier.value == true;
    if (!_suppressed && !_shown && !isScrolling) {
      // Brisk tap inside a ScrollView: emit a clean micro-glint without sticking!
      ctrl.forward(from: 0.28);
      _quickGlintTimer = Timer(const Duration(milliseconds: 95), () {
        if (mounted) _alphaCtrl?.reverse();
      });
      return;
    }
    if (ctrl.value > 0.0 || ctrl.isAnimating) {
      ctrl.reverse();
    }
  }

  void _onCancel(PointerCancelEvent e) {
    if (_activePointerId != e.pointer) return;
    _activePointerId = null;
    _downPos = null;
    _cancelTimers();
    final ctrl = _alphaCtrl;
    if (ctrl != null && (ctrl.value > 0.0 || ctrl.isAnimating)) {
      ctrl.reverse();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled || MediaQuery.disableAnimationsOf(context)) {
      return widget.child;
    }
    final t = GrassBagTokens.of(context);
    final listenable = _repaintListenable;
    // Keep constant CustomPaint tree depth before & after first touch so child
    // glass / shader subtrees NEVER unmount & remount on initial pointer down!
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onDown,
      onPointerMove: _onMove,
      onPointerUp: _onUp,
      onPointerCancel: _onCancel,
      child: CustomPaint(
        foregroundPainter: listenable == null
            ? null
            : _GrassBagInteractiveHighlightPainter(
                repaint: listenable,
                alpha: _alphaAnim!,
                touchPos: _touchPos!,
                isDark: t.isDark,
                accent: widget.accent ?? t.primaryHi,
                borderRadius: widget.borderRadius,
                isPill: widget.isPill,
                isCircle: widget.isCircle,
                paintRimStroke: widget.paintRimStroke,
              ),
        child: widget.child,
      ),
    );
  }
}

class _GrassBagInteractiveHighlightPainter extends CustomPainter {
  _GrassBagInteractiveHighlightPainter({
    required Listenable repaint,
    required this.alpha,
    required this.touchPos,
    required this.isDark,
    required this.accent,
    required this.borderRadius,
    required this.isPill,
    required this.isCircle,
    this.paintRimStroke = true,
  }) : super(repaint: repaint);

  final Animation<double> alpha;
  final ValueNotifier<Offset> touchPos;
  final bool isDark;
  final Color accent;
  final double borderRadius;
  final bool isPill;
  final bool isCircle;
  final bool paintRimStroke;

  @override
  void paint(Canvas canvas, Size size) {
    final a = alpha.value.clamp(0.0, 1.0);
    if (a <= 0.005 || size.width <= 0.5 || size.height <= 0.5) return;
    final rect = Offset.zero & size;
    final isCapsuleShape = !isCircle && (isPill || borderRadius >= 900);
    final rawPos = touchPos.value;
    final pos = Offset(
      rawPos.dx.clamp(0.0, size.width),
      rawPos.dy.clamp(0.0, size.height),
    );
    final radius = math.max(size.shortestSide * 1.15, 58.0);
    final spotRect = Rect.fromCircle(center: pos, radius: radius);

    canvas.save();
    if (isCircle) {
      canvas.clipPath(Path()..addOval(rect));
    } else if (isCapsuleShape) {
      canvas.clipRRect(RRect.fromRectAndRadius(rect, Radius.circular(size.shortestSide * 0.5)));
    } else {
      final r = Radius.circular(borderRadius.clamp(0.0, size.shortestSide * 0.5));
      canvas.clipRSuperellipse(RSuperellipse.fromRectAndRadius(rect, r));
    }
    final spotColor = Color.lerp(Colors.white, accent, isDark ? 0.24 : 0.36)!;
    canvas.drawRect(
      rect,
      Paint()
        ..blendMode = isDark ? BlendMode.plus : BlendMode.srcOver
        ..shader = RadialGradient(
          colors: [
            spotColor.withValues(alpha: (isDark ? 0.18 : 0.22) * a),
            spotColor.withValues(alpha: (isDark ? 0.055 : 0.08) * a),
            Colors.transparent,
          ],
          stops: const [0.0, 0.45, 1.0],
        ).createShader(spotRect),
    );
    canvas.restore();

    if (paintRimStroke) {
      const sw = 0.75;
      const halfSw = sw * 0.5;
      final insetRect = rect.deflate(halfSw);
      final maxR = math.max(0.0, insetRect.shortestSide * 0.5);
      final rimPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = sw
        ..blendMode = isDark ? BlendMode.plus : BlendMode.srcOver
        ..shader = RadialGradient(
          colors: [
            (isDark ? Colors.white : Color.lerp(Colors.white, accent, 0.30)!)
                .withValues(alpha: (isDark ? 0.42 : 0.54) * a),
            accent.withValues(alpha: (isDark ? 0.18 : 0.30) * a),
            Colors.transparent,
          ],
          stops: const [0.0, 0.48, 1.0],
        ).createShader(Rect.fromCircle(center: pos, radius: radius * 0.85));
      if (isCircle) {
        canvas.drawOval(insetRect, rimPaint);
      } else if (isCapsuleShape) {
        canvas.drawRRect(RRect.fromRectAndRadius(insetRect, Radius.circular(maxR)), rimPaint);
      } else {
        final r = Radius.circular((borderRadius - halfSw).clamp(0.0, maxR));
        canvas.drawRSuperellipse(RSuperellipse.fromRectAndRadius(insetRect, r), rimPaint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _GrassBagInteractiveHighlightPainter old) =>
      old.isDark != isDark ||
      old.accent != accent ||
      old.borderRadius != borderRadius ||
      old.isPill != isPill ||
      old.isCircle != isCircle ||
      old.paintRimStroke != paintRimStroke;
}

/// Calm Apple iOS 27 Layer-1 content container & recessed tonal well (`secondarySystemGroupedBackground`
/// for content cards; `tertiarySystemFill` for nested wells, search bars, and inline pills).
///
/// Deliberately omits heavy specular wireframe outlines so scrollable content stays effortless
/// and calm, letting genuine Layer-2 Liquid Glass floating chrome stand out crisply above it.
class GrassBagFresnelGlassSurface extends StatelessWidget {
  const GrassBagFresnelGlassSurface({
    super.key,
    required this.child,
    this.borderRadius = 16.0,
    this.isPill = false,
    this.isCircle = false,
    this.innerWell = false,
    this.elevated = false,
    this.interactive = false,
    this.paintTopSheen = false,
    this.padding,
    this.width,
    this.height,
    this.alignment,
    this.tintColor,
    this.clipBehavior = Clip.none,
  });

  final Widget child;
  final double borderRadius;
  final bool isPill;
  final bool isCircle;
  final bool innerWell;
  final bool elevated;
  final bool interactive;
  final bool paintTopSheen;
  final EdgeInsetsGeometry? padding;
  final double? width;
  final double? height;
  final AlignmentGeometry? alignment;
  final Color? tintColor;
  final Clip clipBehavior;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);

    // Luminous translucent iOS 26/27 Layer-1 cards (zero BackdropFilter cost, 120Hz scroll-safe!)
    // - Content cards (`!innerWell`, no tint): crystal translucent white in Light Mode & luminous
    //   obsidian glass in Dark Mode with crisp 135° Fresnel specular edge highlights so Home cards
    //   and Settings platters feel cohesive & airy next to the floating refractive Liquid Glass chrome!
    // - Recessed wells (`innerWell`, no tint): quiet borderless tonal well that nests effortlessly
    //   inside both cards and floating translucent Liquid Glass sheets.
    final Color surfaceColor;
    if (tintColor != null) {
      surfaceColor = tintColor!;
    } else if (innerWell) {
      surfaceColor = t.isDark
          ? Colors.white.withValues(alpha: isSolid ? 0.095 : 0.082)
          : const Color(0x0F122436);
    } else {
      surfaceColor = t.isDark
          ? Color.lerp(t.cardSolid, Colors.white, 0.035)!
              .withValues(alpha: isSolid ? 1.0 : 0.88)
          : Colors.white.withValues(alpha: isSolid ? 1.0 : 0.93);
    }

    // Crisp hairline border for High Contrast and Solid tier surfaces; in Liquid/Frosted tiers,
    // `GrassBagFresnelRimPainter` paints a unified 135° directional specular rim across cards,
    // inner wells, and tinted capsules (zero conflicting wireframe styles!).
    final BorderSide side;
    if (highContrast) {
      side = BorderSide(color: t.sepStrong, width: 1.1);
    } else if (isSolid) {
      side = BorderSide(
        color: innerWell ? t.sep.withValues(alpha: t.isDark ? 0.18 : 0.15) : t.sep,
        width: innerWell ? 0.55 : 0.65,
      );
    } else if (!innerWell) {
      side = BorderSide(
        color: t.isDark ? Colors.white.withValues(alpha: 0.055) : const Color(0x0C0E1E32),
        width: 0.5,
      );
    } else {
      side = BorderSide.none;
    }

    final isCapsuleShape = !isCircle && (isPill || borderRadius >= 900);
    final ShapeBorder baseShape = isCircle
        ? CircleBorder(side: side)
        : (isCapsuleShape
            ? StadiumBorder(side: side)
            : RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(borderRadius),
                side: side,
              ));

    final hasElevationShadow = elevated && !innerWell;
    final useInlineOuterShadow = hasElevationShadow && isSolid;
    final solidShadows = !useInlineOuterShadow
        ? null
        : [
            BoxShadow(
              color: t.isDark
                  ? Colors.black.withValues(alpha: isSolid ? 0.22 : 0.18)
                  : (isSolid ? const Color(0x0A000000) : const Color(0x080E223A)),
              blurRadius: isSolid ? 12 : 14,
              blurStyle: isSolid ? BlurStyle.normal : BlurStyle.outer,
              offset: Offset(0, isSolid ? 3 : 2),
            ),
          ];

    Widget body = padding != null || alignment != null || width != null || height != null
        ? Container(
            width: width,
            height: height,
            padding: padding,
            alignment: alignment,
            child: child,
          )
        : child;

    if (clipBehavior != Clip.none) {
      body = isCircle
          ? ClipOval(clipBehavior: clipBehavior, child: body)
          : (isCapsuleShape
              ? ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  clipBehavior: clipBehavior,
                  child: body,
                )
              : ClipRSuperellipse(
                  borderRadius: BorderRadius.circular(borderRadius),
                  clipBehavior: clipBehavior,
                  child: body,
                ));
    }

    final useFresnelRim = !isSolid && !highContrast;
    // Keep CustomPaint tree depth constant across runtime thermal/tier switches so child
    // stateful widgets never unmount & remount when `useFresnelRim` toggles!
    Widget decorated = DecoratedBox(
      decoration: ShapeDecoration(
        color: surfaceColor,
        shape: baseShape,
        shadows: solidShadows,
      ),
      child: CustomPaint(
        foregroundPainter: useFresnelRim
            ? GrassBagFresnelRimPainter(
                isDark: t.isDark,
                borderRadius: borderRadius,
                isPill: isPill,
                isCircle: isCircle,
                accent: t.primaryHi,
                tinted: tintColor != null && !innerWell,
                innerWell: innerWell,
                frosted: ambientTier == GrassBagGlassTier.frosted,
                paintTopSheen: paintTopSheen,
              )
            : null,
        child: body,
      ),
    );

    // Clip translucent card shadows strictly to the unshifted exterior (`_InverseGlassShapeClipper`
    // + `BlurStyle.normal`) so there is ZERO shadow bleed inside translucent cards AND ZERO 3px
    // unshadowed crescent gap under the bottom edge!
    if (hasElevationShadow && !isSolid) {
      final shadowShape = isCircle
          ? const CircleBorder()
          : (isCapsuleShape
              ? const StadiumBorder()
              : RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(borderRadius)));
      decorated = Stack(
        fit: StackFit.passthrough,
        clipBehavior: Clip.none,
        children: [
          decorated,
          Positioned.fill(
            child: IgnorePointer(
              child: ClipPath(
                clipper: _InverseGlassShapeClipper(
                  borderRadius: borderRadius,
                  isOval: isCircle,
                  isCapsule: isCapsuleShape,
                ),
                child: DecoratedBox(
                  decoration: ShapeDecoration(
                    shape: shadowShape,
                    shadows: [
                      BoxShadow(
                        color: t.isDark
                            ? Colors.black.withValues(alpha: 0.18)
                            : const Color(0x060E223A),
                        blurRadius: 16,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }

    if (isSolid || !interactive) return decorated;
    return GrassBagInteractiveHighlight(
      borderRadius: borderRadius,
      isPill: isPill,
      isCircle: isCircle,
      accent: t.primaryHi,
      child: decorated,
    );
  }
}

/// Full-bleed screen root layering the static [GrassBagCanvasBackground] behind [child].
/// Avoids `GlassPage`'s unused full-screen `LiquidGlassLayer` + `GeometryTransformTrackingLayer`
/// + per-frame `ClipRSuperellipse` / `MaskFilter.blur` route transition shadow across all 14 routes!
class GrassBagGlassPage extends StatelessWidget {
  const GrassBagGlassPage({
    super.key,
    required this.child,
  });

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final content = Stack(
      fit: StackFit.expand,
      children: [
        const GrassBagCanvasBackground(),
        child,
      ],
    );
    if (GrassBagGlassConfig.useWebOpticalLiquidEngine) {
      return GrassBagWebBackdropScope(child: content);
    }
    return content;
  }
}

class _GrassBagGlassBarLayerScope extends InheritedWidget {
  const _GrassBagGlassBarLayerScope({
    required super.child,
  });

  static bool isInside(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_GrassBagGlassBarLayerScope>() != null;

  @override
  bool updateShouldNotify(covariant _GrassBagGlassBarLayerScope oldWidget) => false;
}

/// Shared Impeller `AdaptiveLiquidGlassLayer` (SwiftUI `GlassEffectContainer` equivalent)
/// that batches sibling floating pills in a navigation bar into ONE single SDF geometry
/// matte + ONE single refraction pass (cutting header GPU passes by up to 67%!).
class GrassBagGlassBarLayer extends StatelessWidget {
  const GrassBagGlassBarLayer({
    super.key,
    required this.tier,
    required this.child,
    this.platformViewBackdrop = false,
    this.blendAmount = 0.0,
    this.settingsOverride,
  });

  final GrassBagGlassTier tier;
  final Widget child;
  final bool platformViewBackdrop;
  final double blendAmount;
  final LiquidGlassSettings? settingsOverride;

  @override
  Widget build(BuildContext context) {
    final effectiveTier = resolveEffectiveGlassTier(context, tier);
    if (effectiveTier == GrassBagGlassTier.solid || platformViewBackdrop) {
      return child;
    }
    // Android & Web full-optical buttons own their individual clipped shader passes
    // over the shared page backdrop without `AdaptiveLiquidGlassLayer` overhead.
    if ((GrassBagGlassConfig.useKyantLiquidEngine ||
            GrassBagGlassConfig.useWebOpticalLiquidEngine) &&
        effectiveTier == GrassBagGlassTier.liquid) {
      return child;
    }
    final t = GrassBagTokens.of(context);
    final opticalStrength = resolveAmbientGlassOpticalStrength(context);
    final navSettings = settingsOverride ??
        GrassBagGlassConfig.navBarSettings(
          t,
          effectiveTier,
          opticalStrength: opticalStrength,
        );
    // Calibrate grouped bar pill bevel depth (`~16-18pt` for `36-44pt` bar pills, matching Apple
    // iOS 26/27 water-droplet curvature while leaving a clean optical plateau in the center).
    final barBevelThickness = effectiveTier == GrassBagGlassTier.liquid && settingsOverride == null
        ? math.min(navSettings.thickness, 16.0 + 4.0 * opticalStrength)
        : navSettings.thickness;
    return AdaptiveLiquidGlassLayer(
      settings: navSettings.copyWith(
        thickness: barBevelThickness,
        shadow: const [],
      ),
      quality: GrassBagGlassConfig.chromeQualityFor(effectiveTier),
      blendAmount: effectiveTier == GrassBagGlassTier.liquid && !kIsWeb ? blendAmount : 0.0,
      clipExpansion: const EdgeInsets.all(14),
      child: _GrassBagGlassBarLayerScope(child: child),
    );
  }
}

/// Public-API materialization progress scope propagated by [GrassBagMaterializeTransition]
/// so both Solid-tier `GrassBagGlass` containers and Dark-mode outer elevation shadows
/// dissolve in exact lock-step with Impeller's shader-level materialization (zero snap-in,
/// zero disembodied dark halo ring at frame 0 or on exit!).
class GrassBagMaterializeScope extends InheritedWidget {
  const GrassBagMaterializeScope({
    super.key,
    this.progress,
    this.animation,
    this.fadeForeground = false,
    required super.child,
  });

  final double? progress;
  final Animation<double>? animation;

  // Only the Android material transition delegates its content fade to the
  // lens. Chat stages and directional transitions already fade the whole page.
  final bool fadeForeground;

  static Animation<double>? animationOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<GrassBagMaterializeScope>()
        ?.animation;
  }

  static double progressOf(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<GrassBagMaterializeScope>();
    if (scope == null) return 1.0;
    final p = scope.progress ?? scope.animation?.value ?? 1.0;
    return p.clamp(0.0, 1.0);
  }

  @override
  bool updateShouldNotify(GrassBagMaterializeScope oldWidget) =>
      oldWidget.progress != progress ||
      oldWidget.animation != animation ||
      oldWidget.fadeForeground != fadeForeground;
}

/// Unified Apple HIG atomic materialization transition across Liquid, Frosted, and Solid tiers.
/// - All tiers reveal the glass shell, outer drop shadow, and foreground icons/text
///   in exact 1:1 lock-step (`glassProgress == contentOpacity == progress`, `contentSigma: 0.0`)
///   so floating toolbars, context menus, popovers, dialogs, and sheets ALWAYS appear and
///   dismiss as ONE cohesive unit — never showing an empty transparent glass shell before
///   content loads in or after content vanishes!
class GrassBagMaterializeTransition extends StatefulWidget {
  const GrassBagMaterializeTransition({
    super.key,
    required this.animation,
    required this.tier,
    required this.child,
    this.alignment = Alignment.center,
    this.scaleFrom = 0.90,
    this.contentSigma = 0.0,
    this.scaleCurve,
  });

  final Animation<double> animation;
  final GrassBagGlassTier tier;
  final Widget child;
  final Alignment alignment;
  final double scaleFrom;
  final double contentSigma;
  final Curve? scaleCurve;

  @override
  State<GrassBagMaterializeTransition> createState() =>
      _GrassBagMaterializeTransitionState();
}

class _GrassBagMaterializeTransitionState
    extends State<GrassBagMaterializeTransition> {
  late CurvedAnimation _scaleCurve;
  late CurvedAnimation _fadeCurve;
  late Animation<double> _scaleAnim;

  void _initCurves() {
    // True UiUi MorphAnimationSettings eject/absorb anchor spring curves while keeping
    // PR #691's 1:1 atomic glassProgress == contentOpacity lock intact!
    _scaleCurve = CurvedAnimation(
      parent: widget.animation,
      curve: widget.scaleCurve ?? UiUiGlassSprings.morphEjectCurve,
      reverseCurve: widget.scaleCurve == Curves.linear
          ? Curves.linear
          : UiUiGlassSprings.morphAbsorbCurve,
    );
    _fadeCurve = CurvedAnimation(
      parent: widget.animation,
      curve: widget.scaleCurve == Curves.linear ? Curves.linear : Curves.easeOutCubic,
      reverseCurve: widget.scaleCurve == Curves.linear ? Curves.linear : Curves.easeInCubic,
    );
    _scaleAnim = Tween<double>(begin: widget.scaleFrom, end: 1.0)
        .animate(_scaleCurve);
  }

  @override
  void initState() {
    super.initState();
    _initCurves();
  }

  @override
  void didUpdateWidget(covariant GrassBagMaterializeTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation ||
        oldWidget.scaleCurve != widget.scaleCurve) {
      _scaleCurve.dispose();
      _fadeCurve.dispose();
      _initCurves();
    } else if (oldWidget.scaleFrom != widget.scaleFrom) {
      _scaleAnim = Tween<double>(begin: widget.scaleFrom, end: 1.0)
          .animate(_scaleCurve);
    }
  }

  @override
  void dispose() {
    _scaleCurve.dispose();
    _fadeCurve.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final effectiveTier = resolveEffectiveGlassTier(context, widget.tier);
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    if (effectiveTier == GrassBagGlassTier.solid) {
      if (reduceMotion) {
        return FadeTransition(opacity: _fadeCurve, child: widget.child);
      }
      return FadeTransition(
        opacity: _fadeCurve,
        child: ScaleTransition(
          alignment: widget.alignment,
          scale: _scaleAnim,
          child: widget.child,
        ),
      );
    }
    // Fade the foreground *inside* each lens. Wrapping the backdrop in an
    // opacity layer instead would separate it from the content it samples.
    if ((GrassBagGlassConfig.useKyantLiquidEngine ||
            GrassBagGlassConfig.useWebOpticalLiquidEngine) &&
        effectiveTier == GrassBagGlassTier.liquid) {
      final body = (!reduceMotion && widget.scaleFrom != 1.0)
          ? ScaleTransition(
              alignment: widget.alignment,
              scale: _scaleAnim,
              child: widget.child,
            )
          : widget.child;
      return GrassBagMaterializeScope(
        animation: widget.animation,
        fadeForeground: true,
        child: body,
      );
    }
    // Unified atomic reveal for `liquid_glass_widgets` tiers (iOS/macOS Liquid & Frosted,
    // Android/Web Frosted): drive `GlassMaterializeScope` directly with identical
    // `glassProgress == contentOpacity == progress` (and `contentSigma: 0.0`) instead of
    // `GlassMaterializeTransition`'s staggered `Interval(0.35, 1.0)` content delay.
    // Glass shell, outer drop shadows (`GrassBagMaterializeScope`), and foreground icons/text
    // appear and dismiss in strict 1:1 lock-step with zero empty-shell intermediate frame!
    final useScale = !reduceMotion && widget.scaleFrom != 1.0;
    return GrassBagMaterializeScope(
      animation: widget.animation,
      child: AnimatedBuilder(
        animation: widget.animation,
        child: widget.child,
        builder: (context, child) {
          final progress = widget.animation.value.clamp(0.0, 1.0);
          final s = useScale ? _scaleAnim.value : 1.0;
          final scoped = GlassMaterializeScope(
            glassProgress: progress,
            contentOpacity: progress,
            contentSigma: 0.0,
            child: child!,
          );
          return LiquidGlassSelfScaleScope(
            selfScaled: LiquidGlassSelfScaleScope.of(context) ||
                (useScale && s < LiquidGlassSelfScaleScope.freezeScaleThreshold),
            child: useScale
                ? Transform.scale(
                    scale: s,
                    alignment: widget.alignment,
                    child: scoped,
                  )
                : scoped,
          );
        },
      ),
    );
  }
}

/// Unified Apple iOS 27 Liquid Glass floating container powered by genuine `liquid_glass_widgets`
/// 1.19.0 ([GlassContainer] / `liquid_glass_render.frag` spherical crystal refraction).
///
/// Use ONLY on floating chrome (composer, approval card, '+' panel, steer popover,
/// remote banner, bottom-centered Toast, floating phone drawer, dialogs, sheets).
/// Never nest refractive glass inside refractive glass!
class GrassBagGlass extends StatelessWidget {
  const GrassBagGlass({
    super.key,
    required this.child,
    required this.tier,
    this.borderRadius = 22,
    this.isOval = false,
    this.elevated = false,
    this.useCardQuality = false,
    this.useSheetSettings = false,
    this.clearGlass = false,
    this.isDialog = false,
    this.useOwnLayer = true,
    this.platformViewBackdrop = false,
    this.interactiveGlow = false,
    this.width,
    this.height,
    this.padding,
    this.alignment,
    this.tintColor,
    this.androidInkRevealGate,
    this.androidForegroundLegibility = false,
    this.clipBehavior = Clip.none,
  });

  final Widget child;
  final GrassBagGlassTier tier;
  final double borderRadius;
  final bool isOval;
  final bool elevated;
  final bool useCardQuality;
  final bool useSheetSettings;

  /// Preserve background detail on media overlays in the Android renderer.
  final bool clearGlass;
  final bool isDialog;
  final bool useOwnLayer;
  final bool platformViewBackdrop;
  final bool interactiveGlow;
  final double? width;
  final double? height;
  final EdgeInsetsGeometry? padding;
  final AlignmentGeometry? alignment;
  final Color? tintColor;
  /// Optional ink gate for a dense transient Android plate. The lens still
  /// uses its full progress; the foreground cannot get ahead of the backdrop.
  final Curve? androidInkRevealGate;

  /// Separate foreground text from live messages under Android's Regular
  /// toolbar or a text-rich sheet. This changes density, not the optics.
  final bool androidForegroundLegibility;

  final Clip clipBehavior;

  static Widget _revealForeground(double visibility, Widget child) {
    return AbsorbPointer(
      absorbing: visibility <= 0.001,
      child: GrassBagControlledOpacity(opacity: visibility, child: child),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final effectiveTier = resolveEffectiveGlassTier(context, tier);
    final highContrast = MediaQuery.highContrastOf(context);
    final materialize =
        context.dependOnInheritedWidgetOfExactType<GrassBagMaterializeScope>();
    final materializeAnim = materialize?.animation;

    if (effectiveTier == GrassBagGlassTier.solid) {
      final innerChild = (padding != null || alignment != null || width != null || height != null)
          ? Container(
              width: width,
              height: height,
              padding: padding,
              alignment: alignment,
              child: child,
            )
          : child;
      Widget buildSolid(double materialize) {
        final baseFill = tintColor ?? t.cardSolid;
        final solidFill = materialize >= 0.999
            ? baseFill
            : baseFill.withValues(alpha: baseFill.a * materialize);
        final solidBorder = materialize >= 0.999
            ? t.sepStrong
            : t.sepStrong.withValues(alpha: t.sepStrong.a * materialize);
        final strokeW = highContrast ? 1.15 : 0.6;
        final isCapsuleSolid = !isOval && borderRadius >= 900;
        final solidShape = isOval
            ? CircleBorder(side: BorderSide(color: solidBorder, width: strokeW))
            : (isCapsuleSolid
                ? StadiumBorder(side: BorderSide(color: solidBorder, width: strokeW))
                : RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(borderRadius),
                    side: BorderSide(color: solidBorder, width: strokeW),
                  ));
        final clippedChild = clipBehavior == Clip.none
            ? innerChild
            : (isOval
                ? ClipOval(clipBehavior: clipBehavior, child: innerChild)
                : (isCapsuleSolid
                    ? ClipRRect(
                        borderRadius: BorderRadius.circular(999),
                        clipBehavior: clipBehavior,
                        child: innerChild,
                      )
                    : ClipRSuperellipse(
                        borderRadius: BorderRadius.circular(borderRadius),
                        clipBehavior: clipBehavior,
                        child: innerChild,
                      )));
        // Constant widget tree depth across materialize progress so Solid sheets/dialogs
        // never remount stateful children on their final entrance frame!
        final body = materializeAnim != null
            ? GrassBagControlledOpacity(opacity: materialize, child: clippedChild)
            : (materialize >= 0.999
                ? clippedChild
                : GrassBagControlledOpacity(opacity: materialize, child: clippedChild));
        return DecoratedBox(
          decoration: ShapeDecoration(
            color: solidFill,
            shape: solidShape,
            shadows: materialize <= 0.01
                ? const []
                : [
                    BoxShadow(
                      color: Colors.black
                          .withValues(alpha: (t.isDark ? 0.28 : 0.08) * materialize),
                      blurRadius: 14,
                      offset: const Offset(0, 4),
                    ),
                  ],
          ),
          child: body,
        );
      }

      if (materializeAnim != null) {
        return AnimatedBuilder(
          animation: materializeAnim,
          builder: (_, __) => buildSolid(materializeAnim.value.clamp(0.0, 1.0)),
        );
      }
      return buildSolid(GrassBagMaterializeScope.progressOf(context));
    }

    final inRefractiveGlass = _isInsideRefractiveGlass(context);
    final inSharedBarLayer = _GrassBagGlassBarLayerScope.isInside(context);
    final isOverlayPlatter = useSheetSettings || isDialog;
    // Enforce Apple HIG Rule 2 (zero glass-on-glass nesting): when placed inside an enclosing
    // refractive glass sheet/menu/drawer (not a new overlay platter), automatically downgrade to
    // a calm non-refractive surface instead of spawning a second nested BackdropFilterLayer!
    if (inRefractiveGlass && !isOverlayPlatter && !inSharedBarLayer) {
      final innerChild = (padding != null || alignment != null || width != null || height != null)
          ? Container(
              width: width,
              height: height,
              padding: padding,
              alignment: alignment,
              child: child,
            )
          : child;
      final nestedFill = tintColor ??
          (t.isDark
              ? Colors.white.withValues(alpha: 0.085)
              : Colors.black.withValues(alpha: 0.05));
      final isCapsuleNested = !isOval && borderRadius >= 900;
      final nestedShape = isOval
          ? CircleBorder(
              side: BorderSide(
                color: highContrast ? t.sepStrong : Colors.transparent,
                width: highContrast ? 1.0 : 0.0,
              ),
            )
          : (isCapsuleNested
              ? StadiumBorder(
                  side: BorderSide(
                    color: highContrast ? t.sepStrong : Colors.transparent,
                    width: highContrast ? 1.0 : 0.0,
                  ),
                )
              : RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(borderRadius),
                  side: BorderSide(
                    color: highContrast ? t.sepStrong : Colors.transparent,
                    width: highContrast ? 1.0 : 0.0,
                  ),
                ));
      final clippedNested = clipBehavior == Clip.none
          ? innerChild
          : (isOval
              ? ClipOval(clipBehavior: clipBehavior, child: innerChild)
              : (isCapsuleNested
                  ? ClipRRect(
                      borderRadius: BorderRadius.circular(999),
                      clipBehavior: clipBehavior,
                      child: innerChild,
                    )
                  : ClipRSuperellipse(
                      borderRadius: BorderRadius.circular(borderRadius),
                      clipBehavior: clipBehavior,
                      child: innerChild,
                    )));
      final nestedWidget = DecoratedBox(
        decoration: ShapeDecoration(color: nestedFill, shape: nestedShape),
        child: clippedNested,
      );
      if (materializeAnim != null) {
        return AnimatedBuilder(
          animation: materializeAnim,
          child: nestedWidget,
          builder: (_, inner) => GrassBagControlledOpacity(
            opacity: materializeAnim.value.clamp(0.0, 1.0),
            child: inner,
          ),
        );
      }
      final mat = GrassBagMaterializeScope.progressOf(context);
      return mat >= 0.999
          ? nestedWidget
          : GrassBagControlledOpacity(opacity: mat, child: nestedWidget);
    }
    final effectiveOwnLayer = isOverlayPlatter ||
        platformViewBackdrop ||
        tintColor != null ||
        (useOwnLayer && !inSharedBarLayer);
    final opticalStrength = resolveAmbientGlassOpticalStrength(context);

    // Web & Non-Impeller 1:1 Android-parity optical Liquid Glass pipeline:
    // full curved SDF lens refraction, chromatic dispersion, Regular tone-mapping,
    // Rec.709 vibrancy, 45° opposite-corner specular rim, and live backdrop sampling!
    if (GrassBagGlassConfig.useWebOpticalLiquidEngine &&
        effectiveTier == GrassBagGlassTier.liquid &&
        !platformViewBackdrop) {
      final reduceDispersion = GrassBagGlassConfig.shouldReduceKyantDispersion;
      // Match Android's `composer-pill` Regular optical glass directly instead of
      // letting the legacy non-Kyant translucent frost veil override Regular mode!
      final effectiveWebTint =
          key == const ValueKey('composer-pill') ? null : tintColor;
      var webStyle = isOverlayPlatter
          ? GrassBagWebGlassStyle.sheet(
              t,
              effectiveTier,
              isDialog: isDialog,
              tintColor: effectiveWebTint,
              opticalStrength: opticalStrength,
              reduceDispersion: reduceDispersion,
            )
          : GrassBagWebGlassStyle.chrome(
              t,
              effectiveTier,
              elevated: elevated,
              clear: clearGlass,
              tintColor: effectiveWebTint,
              opticalStrength: opticalStrength,
              reduceDispersion: reduceDispersion,
            );
      if (androidForegroundLegibility &&
          (webStyle.regularSamples > 0 || (useSheetSettings && !isDialog))) {
        webStyle = webStyle.copyWith(
          surfaceColor: webStyle.surfaceColor.withValues(alpha: 0.85),
        );
      }
      if (height != null && height! <= 52.0 && webStyle.refractionHeight > height! * 0.42) {
        webStyle = webStyle.copyWith(
          refractionHeight: math.min(webStyle.refractionHeight, height! * 0.40),
        );
      }
      final isCapsuleWeb = !isOval && borderRadius >= 900;
      final reveal = materializeAnim != null && materialize!.fadeForeground;
      final inkGate = androidInkRevealGate;
      return GrassBagWebInteractiveGlassSurface(
        style: webStyle,
        borderRadius: BorderRadius.circular(borderRadius),
        isCapsule: isCapsuleWeb,
        isCircle: isOval,
        interactiveGlow: interactiveGlow,
        width: width,
        height: height,
        padding: padding,
        alignment: alignment,
        visibility: materializeAnim == null ? GrassBagMaterializeScope.progressOf(context) : 1.0,
        materializeAnimation: materializeAnim,
        foregroundBuilder: !reveal
            ? null
            : inkGate == null
                ? _revealForeground
                : (vis, child) => _revealForeground(
                      inkGate.transform(vis),
                      child,
                    ),
        clipBehavior: clipBehavior,
        child: reveal ? GrassBagMaterializeScope(child: child) : child,
      );
    }

    // Android Kyant0 Liquid Glass pipeline: crystal-clear curved SDF lens refraction,
    // Rec.709 vibrancy, 45° opposite-corner specular rim, and touch-following InteractiveHighlight!
    if (GrassBagGlassConfig.useKyantLiquidEngine &&
        effectiveTier == GrassBagGlassTier.liquid &&
        !platformViewBackdrop) {
      final reduceDispersion = GrassBagGlassConfig.shouldReduceKyantDispersion;
      var kyantStyle = isOverlayPlatter
          ? KyantLiquidGlassStyle.sheet(
              t,
              effectiveTier,
              isDialog: isDialog,
              tintColor: tintColor,
              opticalStrength: opticalStrength,
              reduceDispersion: reduceDispersion,
            )
          : KyantLiquidGlassStyle.chrome(
              t,
              effectiveTier,
              elevated: elevated,
              clear: clearGlass,
              tintColor: tintColor,
              opticalStrength: opticalStrength,
              reduceDispersion: reduceDispersion,
            );
      if (androidForegroundLegibility &&
          (kyantStyle.regularSamples > 0 || (useSheetSettings && !isDialog))) {
        kyantStyle = kyantStyle.copyWith(
          blurRadius: kyantStyle.regularSamples > 0
              ? math.max(kyantStyle.blurRadius, 5.2)
              : kyantStyle.blurRadius,
          surfaceColor: kyantStyle.surfaceColor.withValues(
            alpha: t.isDark ? 0.86 : 0.84,
          ),
        );
      }
      if (height != null && height! <= 52.0 && kyantStyle.refractionHeight > height! * 0.42) {
        kyantStyle = kyantStyle.copyWith(
          refractionHeight: math.min(kyantStyle.refractionHeight, height! * 0.40),
        );
      }
      final isCapsuleKyant = !isOval && borderRadius >= 900;
      final reveal = materializeAnim != null && materialize!.fadeForeground;
      final inkGate = androidInkRevealGate;
      return KyantInteractiveGlassSurface(
        style: kyantStyle,
        borderRadius: BorderRadius.circular(borderRadius),
        isCapsule: isCapsuleKyant,
        isCircle: isOval,
        interactiveGlow: interactiveGlow,
        width: width,
        height: height,
        padding: padding,
        alignment: alignment,
        visibility: materializeAnim == null ? GrassBagMaterializeScope.progressOf(context) : 1.0,
        materializeAnimation: materializeAnim,
        foregroundBuilder: !reveal
            ? null
            : inkGate == null
                ? _revealForeground
                : (vis, child) => _revealForeground(
                    vis * inkGate.transform(vis), child),
        clipBehavior: clipBehavior,
        // Consume this transition once, not again on every inset button.
        child: reveal ? GrassBagMaterializeScope(child: child) : child,
      );
    }

    final baseSettings = isOverlayPlatter
        ? GrassBagGlassConfig.sheetSettings(
            t,
            effectiveTier,
            isDialog: isDialog,
            opticalStrength: opticalStrength,
          )
        : GrassBagGlassConfig.surfaceSettings(
            t,
            effectiveTier,
            elevated: elevated,
            opticalStrength: opticalStrength,
          );
    final rawBaseShadows = baseSettings.shadow ?? const <BoxShadow>[];
    final sharedBarShadow = !effectiveOwnLayer && inSharedBarLayer;
    // Externalize standalone & grouped-bar shadows via `_InverseGlassShapeClipper` + `BlurStyle.normal`
    // so `LiquidGlassLayer._bakeShadows()` NEVER calls synchronous `picture.toImageSync()`, while every
    // floating pill, sheet, dialog, and bar capsule casts seamless contact + ambient depth!
    final externalizeLightShadow =
        !t.isDark && ((effectiveOwnLayer && rawBaseShadows.isNotEmpty) || sharedBarShadow);
    final externalizeDarkShadow =
        t.isDark && ((effectiveOwnLayer && (isOverlayPlatter || elevated)) || sharedBarShadow);
    final rawSettings = tintColor != null
        ? baseSettings.copyWith(
            bodyMode: GlassBodyMode.clear,
            glassColor: tintColor,
          )
        : baseSettings;
    final resolvedSettings =
        externalizeLightShadow ? rawSettings.copyWith(shadow: const []) : rawSettings;

    final effectiveQuality = useCardQuality
        ? GrassBagGlassConfig.cardQualityFor(effectiveTier)
        : GrassBagGlassConfig.chromeQualityFor(effectiveTier);
    final isCapsule = !isOval && borderRadius >= 900;
    // CRITICAL ROOT-CAUSE FIX:
    // In `GlassQuality.standard` (`Frosted` tier & `useCardQuality: true`), `LightweightLiquidGlass`
    // clips and evaluates a circular-arc `RRect` SDF (`ClipRRect` + `lightweight_glass.frag`).
    // Using `LiquidRoundedRectangle` + `RoundedRectangleBorder` in `standard` quality and
    // `LiquidRoundedSuperellipse` in `premium` quality (plus true `StadiumBorder` for capsules)
    // locks the lower glass pass, child clip, touch glow, and inverse shadow cutout to `0.00px`!
    final useCircularRRect = !isOval && !isCapsule && effectiveQuality == GlassQuality.standard;

    // Proportional bevel clamping when an explicit compact `height` is given (`<= 52pt`) so
    // `34-44pt` floating toolbars/strips have rich water-droplet bevels (`<= 18pt`) without center folding!
    final clampedSettings = (height != null &&
            height! <= 52.0 &&
            resolvedSettings.thickness > height! * 0.44)
        ? resolvedSettings.copyWith(thickness: math.min(height! * 0.43, 18.0))
        : resolvedSettings;

    final LiquidShape liquidShape = isOval
        ? const LiquidOval()
        : (isCapsule
            ? const LiquidRoundedRectangle(borderRadius: 999)
            : (useCircularRRect
                ? LiquidRoundedRectangle(borderRadius: borderRadius)
                : LiquidRoundedSuperellipse(borderRadius: borderRadius)));

    final ShapeBorder matchingFlutterShape = isOval
        ? const CircleBorder()
        : (isCapsule
            ? const StadiumBorder()
            : (useCircularRRect
                ? RoundedRectangleBorder(borderRadius: BorderRadius.circular(borderRadius))
                : RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(borderRadius))));

    // Clip child overflow INSIDE `GlassContainer` rather than clipping `GlassContainer` itself,
    // so `uNativeEdge`'s outer 1-physical-px specular bubble rim is NEVER shaved off or double-AA'd!
    Widget clippedChild = child;
    if (clipBehavior != Clip.none) {
      clippedChild = isOval
          ? ClipOval(clipBehavior: clipBehavior, child: clippedChild)
          : (isCapsule
              ? ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  clipBehavior: clipBehavior,
                  child: clippedChild,
                )
              : (useCircularRRect
                  ? ClipRRect(
                      borderRadius: BorderRadius.circular(borderRadius),
                      clipBehavior: clipBehavior,
                      child: clippedChild,
                    )
                  : ClipRSuperellipse(
                      borderRadius: BorderRadius.circular(borderRadius),
                      clipBehavior: clipBehavior,
                      child: clippedChild,
                    )));
    }

    // Wrap `GlassGlow` INSIDE `GlassContainer` around `clippedChild` (matching `GlassButton`) so:
    // 1) `_RenderGlassGlowLayer._propagateToAncestorLiquidGlass()` finds `GlassContainer`'s layer,
    // 2) In grouped `useOwnLayer: false` bars, `GlassGlow` never paints on top of child text!
    // Keep glow strictly off on desktop pointer surfaces (where wide radial spotlights clip awkwardly)
    // and ultra-restrained on touch surfaces.
    final isDesktopPointer = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux);
    final Widget innerContent = (interactiveGlow && !isDesktopPointer)
        ? GlassGlow(
            clipper: ShapeBorderClipper(shape: matchingFlutterShape),
            glowColor: Color.lerp(Colors.white, tintColor ?? t.primaryHi, 0.20)!
                .withValues(alpha: t.isDark ? 0.11 : 0.14),
            glowRadius: 0.72,
            glowBlurRadius: 6.0,
            glowOpacity: 0.60,
            glowOnTapOnly: true,
            hitTestBehavior: HitTestBehavior.translucent,
            child: clippedChild,
          )
        : clippedChild;

    final Widget rawInteractiveGlass = GlassContainer(
      useOwnLayer: effectiveOwnLayer,
      platformViewBackdrop: platformViewBackdrop,
      quality: effectiveQuality,
      width: width,
      height: height,
      padding: padding,
      alignment: alignment,
      clipBehavior: Clip.none,
      shape: liquidShape,
      settings: effectiveOwnLayer ? clampedSettings : null,
      child: innerContent,
    );
    // Isolate standalone WebGL glass surfaces in their own RepaintBoundary so sibling
    // repaints (blinking carets, status dots, hover highlights) do not force CanvasKit
    // to re-rasterize unrelated BackdropFilter glass layers on every frame.
    final Widget interactiveGlass = (kIsWeb && effectiveOwnLayer)
        ? RepaintBoundary(child: rawInteractiveGlass)
        : rawInteractiveGlass;

    if (externalizeDarkShadow || externalizeLightShadow) {
      final dpr = MediaQuery.devicePixelRatioOf(context);
      // Match `uNativeEdge` +1-physical-px expansion in `liquid_glass_geometry_blended.frag`
      // so the outer drop shadow NEVER paints over the outer 1px specular glass rim!
      final nativeEdgeOutset = (effectiveQuality == GlassQuality.premium &&
              (clampedSettings.frost > 0 || clampedSettings.rimShade > 0 || sharedBarShadow) &&
              dpr > 0)
          ? (math.max(1.0, dpr / 3.0) / dpr)
          : 0.0;
      final List<BoxShadow> baseShadows;
      if (sharedBarShadow) {
        baseShadows = [
          BoxShadow(
            color: t.isDark ? Colors.black.withValues(alpha: 0.24) : const Color(0x100A1424),
            blurRadius: 12,
            offset: const Offset(0, 3.5),
          ),
        ];
      } else if (externalizeDarkShadow) {
        baseShadows = [
          BoxShadow(
            color: Colors.black
                .withValues(alpha: isDialog ? 0.38 : (useSheetSettings ? 0.32 : 0.22)),
            blurRadius: isOverlayPlatter ? 26 : 16,
            offset: Offset(0, isOverlayPlatter ? 9 : 5),
          ),
        ];
      } else {
        baseShadows = [
          for (final s in rawBaseShadows)
            BoxShadow(
              color: s.color,
              blurRadius: s.blurRadius,
              spreadRadius: s.spreadRadius,
              offset: s.offset,
            ),
        ];
      }
      Widget wrapOuterShadow(double materialize, Widget inner) {
        if (kIsWeb) {
          // On WebGL CanvasKit, `BlurStyle.outer` renders strictly outside the shape
          // without allocating an expensive `PathFillType.evenOdd` `ClipPath` stencil mask.
          return Stack(
            fit: StackFit.passthrough,
            clipBehavior: Clip.none,
            children: [
              if (materialize > 0.01)
                Positioned.fill(
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: ShapeDecoration(
                        shape: matchingFlutterShape,
                        shadows: [
                          for (final s in baseShadows)
                            BoxShadow(
                              color: s.color.withValues(alpha: s.color.a * materialize),
                              blurRadius: s.blurRadius,
                              spreadRadius: s.spreadRadius,
                              blurStyle: BlurStyle.outer,
                              offset: s.offset,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              inner,
            ],
          );
        }
        return Stack(
          fit: StackFit.passthrough,
          clipBehavior: Clip.none,
          children: [
            inner,
            if (materialize > 0.01)
              Positioned.fill(
                child: IgnorePointer(
                  child: ClipPath(
                    clipper: _InverseGlassShapeClipper(
                      borderRadius: borderRadius,
                      isOval: isOval,
                      isCapsule: isCapsule,
                      useCircularRRect: useCircularRRect,
                      outset: nativeEdgeOutset,
                    ),
                    child: DecoratedBox(
                      decoration: ShapeDecoration(
                        shape: matchingFlutterShape,
                        shadows: [
                          for (final s in baseShadows)
                            BoxShadow(
                              color: s.color.withValues(alpha: s.color.a * materialize),
                              blurRadius: s.blurRadius,
                              spreadRadius: s.spreadRadius,
                              offset: s.offset,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      }

      if (materializeAnim != null) {
        return AnimatedBuilder(
          animation: materializeAnim,
          child: interactiveGlass,
          builder: (_, inner) =>
              wrapOuterShadow(materializeAnim.value.clamp(0.0, 1.0), inner!),
        );
      }
      return wrapOuterShadow(GrassBagMaterializeScope.progressOf(context), interactiveGlass);
    }
    return interactiveGlass;
  }
}

/// Clips to the exact unquantized exterior of a glass shape so externalized drop shadows
/// never paint inside the glass body, never round by `0.5dp`, and respect `uNativeEdge`.
class _InverseGlassShapeClipper extends CustomClipper<Path> {
  const _InverseGlassShapeClipper({
    required this.borderRadius,
    required this.isOval,
    this.isCapsule = false,
    this.useCircularRRect = false,
    this.outset = 0.0,
  });

  final double borderRadius;
  final bool isOval;
  final bool isCapsule;
  final bool useCircularRRect;
  final double outset;

  @override
  Path getClip(Size size) {
    final outer = Rect.fromLTWH(-72, -72, size.width + 144, size.height + 144);
    final innerRect = (Offset.zero & size).inflate(outset);
    final path = Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(outer);
    if (isOval) {
      path.addOval(innerRect);
    } else if (isCapsule) {
      path.addRRect(
        RRect.fromRectAndRadius(
          innerRect,
          Radius.circular(innerRect.shortestSide * 0.5),
        ),
      );
    } else if (useCircularRRect) {
      final r = (borderRadius + outset).clamp(0.0, innerRect.shortestSide * 0.5);
      path.addRRect(RRect.fromRectAndRadius(innerRect, Radius.circular(r)));
    } else {
      final r = (borderRadius + outset).clamp(0.0, innerRect.shortestSide * 0.5);
      path.addRSuperellipse(
        RSuperellipse.fromRectAndRadius(innerRect, Radius.circular(r)),
      );
    }
    return path;
  }

  @override
  bool shouldReclip(covariant _InverseGlassShapeClipper oldClipper) =>
      oldClipper.borderRadius != borderRadius ||
      oldClipper.isOval != isOval ||
      oldClipper.isCapsule != isCapsule ||
      oldClipper.useCircularRRect != useCircularRRect ||
      (oldClipper.outset - outset).abs() > 0.001;
}

/// 44×44 symmetrical circular Apple iOS 27 Liquid Glass chrome icon button backed by real
/// [GlassButton.custom] with authentic optical refraction, LiquidStretch, and centered icon.
class GrassBagGlassCircleButton extends StatelessWidget {
  const GrassBagGlassCircleButton({
    super.key,
    required this.icon,
    required this.tier,
    required this.onTap,
    this.tooltip,
    this.iconColor,
    this.size = 44,
    this.iconSize = 20,
    this.tintColor,
    this.clearGlass = false,
    this.platformViewBackdrop = false,
    this.useOwnLayer = true,
  });

  final IconData icon;
  final GrassBagGlassTier tier;
  final VoidCallback onTap;
  final String? tooltip;
  final Color? iconColor;
  final double size;
  final double iconSize;
  final Color? tintColor;
  final bool clearGlass;
  final bool platformViewBackdrop;
  final bool useOwnLayer;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final effectiveTier = resolveEffectiveGlassTier(context, tier);
    final highContrast = MediaQuery.highContrastOf(context);
    final inRefractiveGlass = _isInsideRefractiveGlass(context);
    final inSharedBarLayer = _GrassBagGlassBarLayerScope.isInside(context);
    final isSolid = effectiveTier == GrassBagGlassTier.solid ||
        (inRefractiveGlass && !inSharedBarLayer);
    final iconWidget = Icon(icon, size: iconSize, color: iconColor ?? t.text);

    if (isSolid) {
      final solidFill = inRefractiveGlass && !inSharedBarLayer
          ? (tintColor ??
              (t.isDark
                  ? Colors.white.withValues(alpha: 0.11)
                  : Colors.black.withValues(alpha: 0.06)))
          : (tintColor ?? t.cardSolid);
      final solidBtn = Semantics(
        button: true,
        label: tooltip,
        child: GrassBagSpringTap(
          onTap: () {
            GrassBagHaptics.selection();
            onTap();
          },
          pressedScale: 0.94,
          isCircle: true,
          child: Container(
            width: size,
            height: size,
            decoration: ShapeDecoration(
              color: solidFill,
              shape: CircleBorder(
                side: BorderSide(
                  color: (inRefractiveGlass && !highContrast)
                      ? Colors.transparent
                      : t.sepStrong,
                  width: highContrast ? 1.15 : 0.65,
                ),
              ),
              shadows: inRefractiveGlass
                  ? null
                  : [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: t.isDark ? 0.24 : 0.08),
                        blurRadius: 10,
                        offset: const Offset(0, 3),
                      ),
                    ],
            ),
            child: Center(child: iconWidget),
          ),
        ),
      );
      return tooltip != null
          ? Tooltip(message: tooltip!, excludeFromSemantics: true, child: solidBtn)
          : solidBtn;
    }

    final effectiveOwnLayer =
        platformViewBackdrop || tintColor != null || (useOwnLayer && !inSharedBarLayer);
    final opticalStrength = resolveAmbientGlassOpticalStrength(context);
    final materialize =
        context.dependOnInheritedWidgetOfExactType<GrassBagMaterializeScope>();
    final materializeAnim = materialize?.animation;
    final buttonMaterializeAnim =
        (materialize?.fadeForeground ?? false) ? materializeAnim : null;
    final buttonMaterializeVis = buttonMaterializeAnim == null &&
            (materialize?.fadeForeground ?? false)
        ? GrassBagMaterializeScope.progressOf(context)
        : 1.0;

    // Web & Non-Impeller 1:1 Android-parity circle droplet button:
    if (GrassBagGlassConfig.useWebOpticalLiquidEngine &&
        effectiveTier == GrassBagGlassTier.liquid &&
        !platformViewBackdrop) {
      var btnStyle = GrassBagWebGlassStyle.button(
        t,
        effectiveTier,
        tint: tintColor,
        regular: !clearGlass,
        clear: clearGlass,
        opticalStrength: opticalStrength,
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
      );
      final maxRefractionH = math.min(btnStyle.refractionHeight, size * 0.38);
      if (btnStyle.refractionHeight > maxRefractionH) {
        btnStyle = btnStyle.copyWith(refractionHeight: maxRefractionH);
      }
      final webBtn = Semantics(
        button: true,
        label: tooltip,
        child: GrassBagWebInteractiveGlassButton(
          style: btnStyle,
          isCircle: true,
          isCapsule: false,
          width: size,
          height: size,
          visibility: buttonMaterializeVis,
          materializeAnimation: buttonMaterializeAnim,
          haptic: false,
          suppressStretch: isGrassBagLongPressActive(context),
          onTap: () {
            HapticFeedback.selectionClick();
            onTap();
          },
          child: iconWidget,
        ),
      );
      return tooltip != null
          ? Tooltip(message: tooltip!, excludeFromSemantics: true, child: webBtn)
          : webBtn;
    }

    // Android Kyant0 `LiquidButton` circle droplet: single-pass curved crystal lens,
    // magnetic tanh stretch, and touch-point radial spotlight!
    if (GrassBagGlassConfig.useKyantLiquidEngine &&
        effectiveTier == GrassBagGlassTier.liquid &&
        !platformViewBackdrop) {
      var btnStyle = KyantLiquidGlassStyle.button(
        t,
        effectiveTier,
        tint: tintColor,
        regular: !clearGlass,
        clear: clearGlass,
        textBackdropBlur: !clearGlass,
        opticalStrength: opticalStrength,
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
      );
      final maxRefractionH = math.min(btnStyle.refractionHeight, size * 0.38);
      if (btnStyle.refractionHeight > maxRefractionH) {
        btnStyle = btnStyle.copyWith(refractionHeight: maxRefractionH);
      }
      final kyantBtn = Semantics(
        button: true,
        label: tooltip,
        child: KyantInteractiveGlassButton(
          style: btnStyle,
          isCircle: true,
          isCapsule: false,
          width: size,
          height: size,
          visibility: buttonMaterializeVis,
          materializeAnimation: buttonMaterializeAnim,
          haptic: false,
          suppressStretch: isGrassBagLongPressActive(context),
          onTap: () {
            HapticFeedback.selectionClick();
            onTap();
          },
          child: iconWidget,
        ),
      );
      return tooltip != null
          ? Tooltip(message: tooltip!, excludeFromSemantics: true, child: kyantBtn)
          : kyantBtn;
    }

    final longPressActive = isGrassBagLongPressActive(context);
    final inScrollable = Scrollable.maybeOf(context) != null;
    final rawNavSettings = !effectiveOwnLayer
        ? null
        : GrassBagGlassConfig.navBarSettings(
            t,
            effectiveTier,
            opticalStrength: opticalStrength,
          );
    final effectiveQuality = GrassBagGlassConfig.chromeQualityFor(effectiveTier);
    final clampedButtonSettings = rawNavSettings?.copyWith(
      thickness: math.min(rawNavSettings.thickness, math.min(size * 0.43, 18.0)),
      shadow: const [],
    );
    final isDesktopPointer = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux);
    Widget btn = Semantics(
      button: true,
      label: tooltip,
      child: GlassButton.custom(
        onTap: () {
          HapticFeedback.selectionClick();
          onTap();
        },
        width: size,
        height: size,
        shape: const LiquidOval(),
        useOwnLayer: effectiveOwnLayer,
        quality: effectiveQuality,
        surfaceStyle: GlassSurfaceStyle.glass,
        tintColor: tintColor,
        platformViewBackdrop: platformViewBackdrop,
        settings: clampedButtonSettings,
        // Yield scale & drag stretch cleanly on desktop pointers, during long-press scrub,
        // and inside Scrollables so hover/click stays crisp and Apple-native (no rubbery bloat or fog!).
        interactionScale: (isDesktopPointer || longPressActive || inScrollable) ? 1.0 : 1.04,
        stretch: (isDesktopPointer || longPressActive || inScrollable)
            ? 0.0
            : (effectiveOwnLayer ? 0.18 : 0.0),
        persistPressOnDrag: !inScrollable,
        anchorStretch: true,
        ambientBaseLight: isDesktopPointer ? (t.isDark ? 0.08 : 0.12) : null,
        pressLightColor: Colors.white.withValues(alpha: t.isDark ? 0.60 : 0.78),
        glowRadius: (isDesktopPointer || inScrollable) ? 0.0 : 0.82,
        glowBlurRadius: 6.0,
        glowOpacity: 0.52,
        glowColor: (isDesktopPointer || inScrollable)
            ? Colors.transparent
            : Color.lerp(Colors.white, tintColor ?? t.primaryHi, 0.22)!
                .withValues(alpha: t.isDark ? 0.16 : 0.14),
        child: iconWidget,
      ),
    );
    if (!platformViewBackdrop) {
      final shadowSeed = tintColor ?? (t.isDark ? Colors.black : const Color(0xFF0A1424));
      final baseShadowAlpha = t.isDark ? 0.24 : 0.065;
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final outset = (effectiveQuality == GlassQuality.premium && dpr > 0)
          ? (math.max(1.0, dpr / 3.0) / dpr)
          : 0.0;
      Widget wrapCircleShadow(double mat, Widget inner) {
        if (kIsWeb) {
          return RepaintBoundary(
            child: Stack(
              fit: StackFit.passthrough,
              clipBehavior: Clip.none,
              children: [
                if (mat > 0.01)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: ShapeDecoration(
                          shape: const CircleBorder(),
                          shadows: [
                            BoxShadow(
                              color: shadowSeed.withValues(alpha: baseShadowAlpha * mat),
                              blurRadius: 11,
                              blurStyle: BlurStyle.outer,
                              offset: const Offset(0, 3.5),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                inner,
              ],
            ),
          );
        }
        return Stack(
          fit: StackFit.passthrough,
          clipBehavior: Clip.none,
          children: [
            inner,
            if (mat > 0.01)
              Positioned.fill(
                child: IgnorePointer(
                  child: ClipPath(
                    clipper: _InverseGlassShapeClipper(
                      borderRadius: size * 0.5,
                      isOval: true,
                      outset: outset,
                    ),
                    child: DecoratedBox(
                      decoration: ShapeDecoration(
                        shape: const CircleBorder(),
                        shadows: [
                          BoxShadow(
                            color: shadowSeed.withValues(alpha: baseShadowAlpha * mat),
                            blurRadius: 11,
                            offset: const Offset(0, 3.5),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      }

      if (materializeAnim != null) {
        btn = AnimatedBuilder(
          animation: materializeAnim,
          child: btn,
          builder: (_, inner) =>
              wrapCircleShadow(materializeAnim.value.clamp(0.0, 1.0), inner!),
        );
      } else {
        btn = wrapCircleShadow(GrassBagMaterializeScope.progressOf(context), btn);
      }
    }
    return tooltip != null
        ? Tooltip(message: tooltip!, excludeFromSemantics: true, child: btn)
        : btn;
  }
}

/// Interactive stadium-shaped Apple iOS 27 Liquid Glass pill button backed by [GlassButton.custom]
/// (floating chat title pill, secondary page title pills, prominent tinted glass pills, and action badges).
class GrassBagGlassPillButton extends StatelessWidget {
  const GrassBagGlassPillButton({
    super.key,
    required this.child,
    required this.tier,
    required this.onTap,
    this.height = 44,
    this.padding = const EdgeInsets.symmetric(horizontal: 18),
    this.tintColor,
    this.clearGlass = false,
    this.borderRadius = 999,
    this.prominent = false,
    this.platformViewBackdrop = false,
    this.useOwnLayer = true,
  });

  final Widget child;
  final GrassBagGlassTier tier;
  final VoidCallback onTap;
  final double height;
  final EdgeInsetsGeometry padding;
  final Color? tintColor;
  final bool clearGlass;
  final double borderRadius;
  final bool prominent;
  final bool platformViewBackdrop;
  final bool useOwnLayer;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final effectiveTier = resolveEffectiveGlassTier(context, tier);
    final highContrast = MediaQuery.highContrastOf(context);
    final inRefractiveGlass = _isInsideRefractiveGlass(context);
    final inSharedBarLayer = _GrassBagGlassBarLayerScope.isInside(context);
    final isSolid = effectiveTier == GrassBagGlassTier.solid ||
        (inRefractiveGlass && !inSharedBarLayer);

    if (isSolid) {
      final fill = prominent
          ? (tintColor ?? t.primary)
          : (inRefractiveGlass && !inSharedBarLayer
              ? (tintColor ??
                  (t.isDark
                      ? Colors.white.withValues(alpha: 0.11)
                      : Colors.black.withValues(alpha: 0.06)))
              : (tintColor ?? t.cardSolid));
      final isCapsulePill = borderRadius >= 900;
      return Semantics(
        button: true,
        child: GrassBagSpringTap(
          onTap: () {
            GrassBagHaptics.selection();
            onTap();
          },
          pressedScale: 0.96,
          borderRadius: borderRadius,
          child: SizedBox(
            height: height,
            child: DecoratedBox(
              decoration: ShapeDecoration(
                color: fill,
                shape: isCapsulePill
                    ? StadiumBorder(
                        side: BorderSide(
                          color: (prominent || (inRefractiveGlass && !highContrast))
                              ? Colors.transparent
                              : t.sepStrong,
                          width: highContrast ? 1.15 : 0.65,
                        ),
                      )
                    : RoundedSuperellipseBorder(
                        borderRadius: BorderRadius.circular(borderRadius),
                        side: BorderSide(
                          color: (prominent || (inRefractiveGlass && !highContrast))
                              ? Colors.transparent
                              : t.sepStrong,
                          width: highContrast ? 1.15 : 0.65,
                        ),
                      ),
                shadows: inRefractiveGlass
                    ? null
                    : [
                        BoxShadow(
                          color: (prominent ? (tintColor ?? t.primary) : Colors.black)
                              .withValues(alpha: t.isDark ? 0.24 : (prominent ? 0.20 : 0.08)),
                          blurRadius: 10,
                          offset: const Offset(0, 3),
                        ),
                      ],
              ),
              child: Padding(
                padding: padding,
                child: Align(
                  alignment: Alignment.center,
                  widthFactor: 1.0,
                  child: child,
                ),
              ),
            ),
          ),
        ),
      );
    }

    final effectiveOwnLayer = platformViewBackdrop ||
        prominent ||
        tintColor != null ||
        (useOwnLayer && !inSharedBarLayer);
    final opticalStrength = resolveAmbientGlassOpticalStrength(context);
    final materialize =
        context.dependOnInheritedWidgetOfExactType<GrassBagMaterializeScope>();
    final materializeAnim = materialize?.animation;
    final buttonMaterializeAnim =
        (materialize?.fadeForeground ?? false) ? materializeAnim : null;
    final buttonMaterializeVis = buttonMaterializeAnim == null &&
            (materialize?.fadeForeground ?? false)
        ? GrassBagMaterializeScope.progressOf(context)
        : 1.0;

    // Web & Non-Impeller 1:1 Android-parity stadium pill button:
    if (GrassBagGlassConfig.useWebOpticalLiquidEngine &&
        effectiveTier == GrassBagGlassTier.liquid &&
        !platformViewBackdrop) {
      var pillStyle = GrassBagWebGlassStyle.button(
        t,
        effectiveTier,
        tint: prominent ? (tintColor ?? t.primary) : tintColor,
        elevated: prominent,
        regular: !clearGlass,
        clear: clearGlass,
        opticalStrength: opticalStrength,
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
      );
      final maxRefractionH = math.min(pillStyle.refractionHeight, height * 0.40);
      if (pillStyle.refractionHeight > maxRefractionH) {
        pillStyle = pillStyle.copyWith(refractionHeight: maxRefractionH);
      }
      final isCapsuleWeb = borderRadius >= 900;
      return Semantics(
        button: true,
        child: GrassBagWebInteractiveGlassButton(
          style: pillStyle,
          isCapsule: isCapsuleWeb,
          isCircle: false,
          borderRadius: BorderRadius.circular(borderRadius),
          height: height,
          padding: padding,
          visibility: buttonMaterializeVis,
          materializeAnimation: buttonMaterializeAnim,
          haptic: false,
          suppressStretch: isGrassBagLongPressActive(context),
          onTap: () {
            HapticFeedback.selectionClick();
            onTap();
          },
          child: child,
        ),
      );
    }

    // Android Kyant0 `LiquidButton` stadium pill: single-pass curved SDF lens, BlendMode.hue
    // prominent tinting, opposite-corner 45° specular rim, and touch spotlight!
    if (GrassBagGlassConfig.useKyantLiquidEngine &&
        effectiveTier == GrassBagGlassTier.liquid &&
        !platformViewBackdrop) {
      var pillStyle = KyantLiquidGlassStyle.button(
        t,
        effectiveTier,
        tint: prominent ? (tintColor ?? t.primary) : tintColor,
        elevated: prominent,
        regular: !clearGlass,
        clear: clearGlass,
        textBackdropBlur: !clearGlass,
        opticalStrength: opticalStrength,
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
      );
      final maxRefractionH = math.min(pillStyle.refractionHeight, height * 0.40);
      if (pillStyle.refractionHeight > maxRefractionH) {
        pillStyle = pillStyle.copyWith(refractionHeight: maxRefractionH);
      }
      final isCapsuleKyant = borderRadius >= 900;
      return Semantics(
        button: true,
        child: KyantInteractiveGlassButton(
          style: pillStyle,
          isCapsule: isCapsuleKyant,
          isCircle: false,
          borderRadius: BorderRadius.circular(borderRadius),
          height: height,
          padding: padding,
          visibility: buttonMaterializeVis,
          materializeAnimation: buttonMaterializeAnim,
          haptic: false,
          suppressStretch: isGrassBagLongPressActive(context),
          onTap: () {
            HapticFeedback.selectionClick();
            onTap();
          },
          child: child,
        ),
      );
    }

    final longPressActive = isGrassBagLongPressActive(context);
    final baseSettings = GrassBagGlassConfig.navBarSettings(
      t,
      effectiveTier,
      opticalStrength: opticalStrength,
    );
    final isLiquid = effectiveTier == GrassBagGlassTier.liquid;
    final clampedBevel = math.min(baseSettings.thickness, math.min(height * 0.43, 18.0));
    final resolvedSettings = !effectiveOwnLayer
        ? null
        : (prominent
            ? baseSettings.copyWith(
                bodyMode: GlassBodyMode.clear,
                glassColor: (tintColor ?? t.primary).withValues(alpha: t.isDark ? 0.82 : 0.88),
                thickness: isLiquid ? math.min(18.0, height * 0.43) : 1.0,
                refractiveIndex: isLiquid ? (1.18 + 0.10 * opticalStrength) : 1.01,
                lensModel: GlassLensModel.paraxial,
                chromaticAberration: isLiquid && opticalStrength > 0.55
                    ? ((opticalStrength - 0.55) / 0.45) * 0.045
                    : 0.0,
                rimLight: isLiquid ? 0.86 : 0.0,
                rimShade: isLiquid ? 0.24 : 0.0,
                shadow: const [],
              )
            : baseSettings.copyWith(thickness: clampedBevel, shadow: const []));

    final isCapsulePill = borderRadius >= 900;
    final effectiveQuality = GrassBagGlassConfig.chromeQualityFor(effectiveTier);
    final useCircularPillRRect = !isCapsulePill && effectiveQuality == GlassQuality.standard;
    final LiquidShape pillLiquidShape = isCapsulePill
        ? const LiquidRoundedRectangle(borderRadius: 999)
        : (useCircularPillRRect
            ? LiquidRoundedRectangle(borderRadius: borderRadius)
            : LiquidRoundedSuperellipse(borderRadius: borderRadius));

    final inScrollable = Scrollable.maybeOf(context) != null;
    final isDesktopPointer = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux);
    Widget pillBtn = Semantics(
      button: true,
      child: GlassButton.custom(
        onTap: () {
          HapticFeedback.selectionClick();
          onTap();
        },
        height: height,
        shape: pillLiquidShape,
        useOwnLayer: effectiveOwnLayer,
        platformViewBackdrop: platformViewBackdrop,
        quality: effectiveQuality,
        surfaceStyle: GlassSurfaceStyle.glass,
        style: GlassButtonStyle.filled,
        tintColor: prominent ? null : tintColor,
        settings: resolvedSettings,
        interactionScale: (isDesktopPointer || longPressActive || inScrollable) ? 1.0 : 1.028,
        stretch: (isDesktopPointer || longPressActive || inScrollable)
            ? 0.0
            : (effectiveOwnLayer ? 0.14 : 0.0),
        persistPressOnDrag: !inScrollable,
        anchorStretch: true,
        ambientBaseLight: isDesktopPointer ? (t.isDark ? 0.075 : 0.11) : null,
        pressLightColor: Colors.white.withValues(alpha: t.isDark ? 0.58 : 0.76),
        glowRadius: (isDesktopPointer || inScrollable) ? 0.0 : 0.82,
        glowBlurRadius: 6.0,
        glowOpacity: 0.50,
        glowColor: (isDesktopPointer || inScrollable)
            ? Colors.transparent
            : Color.lerp(Colors.white, tintColor ?? t.primaryHi, 0.22)!
                .withValues(alpha: t.isDark ? 0.15 : 0.13),
        child: Padding(
          padding: padding,
          child: child,
        ),
      ),
    );
    if (!platformViewBackdrop) {
      final dpr = MediaQuery.devicePixelRatioOf(context);
      final outset = (effectiveQuality == GlassQuality.premium && dpr > 0)
          ? (math.max(1.0, dpr / 3.0) / dpr)
          : 0.0;
      final shadowShape = isCapsulePill
          ? const StadiumBorder()
          : (useCircularPillRRect
              ? RoundedRectangleBorder(borderRadius: BorderRadius.circular(borderRadius))
              : RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(borderRadius)));
      final shadowSeed = prominent
          ? (tintColor ?? t.primary)
          : (t.isDark ? Colors.black : const Color(0xFF0A1424));
      final basePillShadowAlpha =
          prominent ? (t.isDark ? 0.26 : 0.18) : (t.isDark ? 0.24 : 0.065);
      Widget wrapPillShadow(double mat, Widget inner) {
        if (kIsWeb) {
          return RepaintBoundary(
            child: Stack(
              fit: StackFit.passthrough,
              clipBehavior: Clip.none,
              children: [
                if (mat > 0.01)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: ShapeDecoration(
                          shape: shadowShape,
                          shadows: [
                            BoxShadow(
                              color: shadowSeed.withValues(alpha: basePillShadowAlpha * mat),
                              blurRadius: 11,
                              blurStyle: BlurStyle.outer,
                              offset: const Offset(0, 3.5),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                inner,
              ],
            ),
          );
        }
        return Stack(
          fit: StackFit.passthrough,
          clipBehavior: Clip.none,
          children: [
            inner,
            if (mat > 0.01)
              Positioned.fill(
                child: IgnorePointer(
                  child: ClipPath(
                    clipper: _InverseGlassShapeClipper(
                      borderRadius: borderRadius,
                      isOval: false,
                      isCapsule: isCapsulePill,
                      useCircularRRect: useCircularPillRRect,
                      outset: outset,
                    ),
                    child: DecoratedBox(
                      decoration: ShapeDecoration(
                        shape: shadowShape,
                        shadows: [
                          BoxShadow(
                            color: shadowSeed.withValues(alpha: basePillShadowAlpha * mat),
                            blurRadius: 11,
                            offset: const Offset(0, 3.5),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      }

      if (materializeAnim != null) {
        pillBtn = AnimatedBuilder(
          animation: materializeAnim,
          child: pillBtn,
          builder: (_, inner) =>
              wrapPillShadow(materializeAnim.value.clamp(0.0, 1.0), inner!),
        );
      } else {
        pillBtn = wrapPillShadow(GrassBagMaterializeScope.progressOf(context), pillBtn);
      }
    }
    return pillBtn;
  }
}

/// Native iOS 26 Liquid Glass search capsule with liquid-glass text selection toolbar,
/// `TextInputAction.search`, and a full `36×40dp` opaque clear tap target (replacing
/// `GlassSearchBar`'s unpadded `18×18dp` clear icon).
class GrassBagGlassSearchBar extends StatefulWidget {
  const GrassBagGlassSearchBar({
    super.key,
    this.controller,
    this.placeholder = '搜索',
    this.onChanged,
    this.onSubmitted,
    required this.tier,
    this.insideGlass = false,
  });

  final TextEditingController? controller;
  final String placeholder;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final GrassBagGlassTier tier;
  final bool insideGlass;

  @override
  State<GrassBagGlassSearchBar> createState() => _GrassBagGlassSearchBarState();
}

class _GrassBagGlassSearchBarState extends State<GrassBagGlassSearchBar> {
  TextEditingController? _ownedCtrl;
  bool _hasText = false;

  TextEditingController get _ctrl => widget.controller ?? (_ownedCtrl ??= TextEditingController());

  @override
  void initState() {
    super.initState();
    _hasText = _ctrl.text.isNotEmpty;
    _ctrl.addListener(_onTextTick);
  }

  @override
  void didUpdateWidget(covariant GrassBagGlassSearchBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      (oldWidget.controller ?? _ownedCtrl)?.removeListener(_onTextTick);
      _hasText = _ctrl.text.isNotEmpty;
      _ctrl.addListener(_onTextTick);
    }
  }

  void _onTextTick() {
    final next = _ctrl.text.isNotEmpty;
    if (next != _hasText && mounted) {
      setState(() => _hasText = next);
    }
  }

  @override
  void dispose() {
    (widget.controller ?? _ownedCtrl)?.removeListener(_onTextTick);
    _ownedCtrl?.dispose();
    super.dispose();
  }

  void _clear() {
    HapticFeedback.selectionClick();
    _ctrl.clear();
    widget.onChanged?.call('');
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final effectiveTier = resolveEffectiveGlassTier(context, widget.tier);
    final highContrast = MediaQuery.highContrastOf(context);
    final isSolid = effectiveTier == GrassBagGlassTier.solid;
    final inRefractiveGlass = _isInsideRefractiveGlass(context);
    final field = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 40),
      child: Row(
        children: [
          const SizedBox(width: 12),
          Icon(CupertinoIcons.search, size: 17, color: t.text3),
          const SizedBox(width: 7),
          Expanded(
            child: CupertinoTextField(
              controller: _ctrl,
              onChanged: widget.onChanged,
              onSubmitted: widget.onSubmitted,
              placeholder: widget.placeholder,
              placeholderStyle: TextStyle(fontSize: 14, color: t.text3),
              style: TextStyle(fontSize: 14, color: t.text),
              cursorColor: t.primary,
              textInputAction: TextInputAction.search,
              decoration: null,
              padding: const EdgeInsets.symmetric(vertical: 8),
              contextMenuBuilder: buildGrassBagEditableContextMenu,
            ),
          ),
          AnimatedSwitcher(
            duration: GrassBagMotion.duration(context, GrassBagMotion.microDuration),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            transitionBuilder: (child, anim) => FadeTransition(
              opacity: anim,
              child: ScaleTransition(
                scale: Tween<double>(begin: 0.72, end: 1.0).animate(anim),
                child: child,
              ),
            ),
            child: _hasText
                ? Tooltip(
                    key: const ValueKey('search-clear'),
                    message: '清除搜索',
                    excludeFromSemantics: true,
                    child: Semantics(
                      button: true,
                      label: '清除搜索',
                      child: GrassBagSpringTap(
                        onTap: _clear,
                        pressedScale: 0.88,
                        enablePointerGlow: false,
                        child: SizedBox(
                          width: 40,
                          height: 40,
                          child: Center(
                            child: Icon(
                              CupertinoIcons.clear_circled_solid,
                              size: 17,
                              color: t.text3,
                            ),
                          ),
                        ),
                      ),
                    ),
                  )
                : const SizedBox(key: ValueKey('search-pad'), width: 12),
          ),
        ],
      ),
    );
    if (!isSolid) {
      // Inside a floating glass drawer or sheet (`insideGlass == true` or nested in refractive glass),
      // follow Apple iOS 26 Rule 2 (zero nested refractive glass, zero fat white plastic borders!):
      // render a calm, borderless translucent recessed capsule (`tertiarySystemFill`).
      if (widget.insideGlass || inRefractiveGlass) {
        return DecoratedBox(
          decoration: ShapeDecoration(
            color: t.isDark
                ? Colors.white.withValues(alpha: 0.095)
                : Colors.black.withValues(alpha: 0.055),
            shape: const StadiumBorder(),
          ),
          child: field,
        );
      }
      return GrassBagGlass(
        tier: effectiveTier,
        borderRadius: 999,
        height: 40,
        useOwnLayer: true,
        interactiveGlow: false,
        clipBehavior: Clip.antiAlias,
        child: field,
      );
    }
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: t.cardSolid,
        shape: StadiumBorder(
          side: BorderSide(
            color: (t.isDark || highContrast) ? t.sepStrong : t.sep,
            width: highContrast ? 1.1 : 0.7,
          ),
        ),
      ),
      child: field,
    );
  }
}

/// Respects ancestor `InheritedLiquidGlass.avoidsRefraction` strictly so transient lifted lenses
/// (`GlassSwitch`, `GlassSegmentedControl`, `GlassSlider`) NEVER nest a second `BackdropFilterLayer`
/// inside an enclosing `GrassBagGlass` sheet or deck (eliminating GPU tile-memory thrash, dropped
/// surfaces, and compositor ghosting). Outside glass overlays (e.g., Layer-1 settings cards),
/// controls retain full 3D GPU paraxial droplet refraction on press/drag!
class _GrassBagLensScope extends StatelessWidget {
  const _GrassBagLensScope({
    required this.tier,
    required this.child,
  });

  final GrassBagGlassTier tier;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return child;
  }
}

/// Calibrated Apple iOS 27 `_UILiquidLensView` optical settings for interactive switch,
/// slider, and segmented-control thumbs (0 shaders at rest; crisp paraxial droplet lens on drag).
LiquidGlassSettings _interactiveLensSettings(
  GrassBagGlassTier tier, {
  double refractiveIndex = 1.24,
  double chromaticAberration = 0.03,
  double opticalStrength = GrassBagGlassConfig.defaultOpticalStrength,
}) {
  if (tier != GrassBagGlassTier.liquid || kIsWeb) {
    return LiquidGlassSettings.ios27Indicator.copyWith(
      lensModel: GlassLensModel.paraxial,
      refractiveIndex: 1.16,
      chromaticAberration: 0.0,
    );
  }
  final s = opticalStrength.clamp(0.0, 1.0);
  final scaledN = (1.16 + (refractiveIndex - 1.16) * (0.6 + 0.8 * s)).clamp(1.16, 1.32);
  final scaledCa = GrassBagGlassConfig.scaleChromatic(
    s,
    math.min(0.03, chromaticAberration),
    math.min(0.08, chromaticAberration * 2.5),
  );
  return LiquidGlassSettings.ios27Indicator.copyWith(
    lensModel: GlassLensModel.paraxial,
    refractiveIndex: scaledN,
    chromaticAberration: scaledCa,
    lightIntensity: 0.0,
    ambientStrength: 0.0,
    fresnelStrength: 0.0,
    rimLight: 0.88,
    rimShade: 0.36,
  );
}

/// Authentic Apple iOS 27 [GlassSwitch]:
/// Canonical UiUi Liquid Lens Switch for GrassBag (`63×28` track, `37×24` pill -> `58×38.3`
/// lifted crystal-clear refracting droplet on press/drag/tap, `220ms` hang time, `±12pt`
/// rubberband resistance, and automatic Liquid / Frosted / Solid + `disableAnimations` adaptation).
class GrassBagLiquidSwitch extends StatelessWidget {
  const GrassBagLiquidSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    this.tier,
    this.activeColor,
    this.inactiveColor,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final GrassBagGlassTier? tier;
  final Color? activeColor;
  final Color? inactiveColor;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final effectiveTier = resolveEffectiveGlassTier(
      context,
      tier ?? resolveAmbientGlassTier(context),
    );
    final resolvedActive = activeColor ??
        (t.isDark ? const Color(0xFF30D158) : const Color(0xFF34C759));
    final resolvedInactive = inactiveColor ??
        (t.isDark ? const Color(0x4DEBEBF5) : const Color(0x363C3C43));

    if (GrassBagGlassConfig.useWebOpticalLiquidEngine &&
        effectiveTier == GrassBagGlassTier.liquid) {
      return GrassBagWebLiquidSwitch(
        value: value,
        onChanged: onChanged,
        activeColor: resolvedActive,
        inactiveColor: resolvedInactive,
        opticalStrength: resolveAmbientGlassOpticalStrength(context),
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
      );
    }

    return KyantLiquidSwitch(
      value: value,
      onChanged: onChanged,
      activeColor: resolvedActive,
      inactiveColor: resolvedInactive,
      tier: effectiveTier,
      opticalStrength: resolveAmbientGlassOpticalStrength(context),
      reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
    );
  }
}

/// - Calibrated `63×28` UiUi capsule proportions (`37×24` elongated pill thumb)
/// - Zero GPU shaders at rest; elastically lifts into a real 3D `LiquidLens` crystal
///   water-droplet lens with chromatic rim dispersion and spring jump on press/drag!
class GrassBagGlassSwitch extends StatelessWidget {
  const GrassBagGlassSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    required this.tier,
    this.activeColor,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final GrassBagGlassTier tier;
  final Color? activeColor;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final effectiveTier = resolveEffectiveGlassTier(context, tier);
    final isSolid = effectiveTier == GrassBagGlassTier.solid;
    final resolvedActive = activeColor ??
        (t.isDark ? const Color(0xFF30D158) : const Color(0xFF34C759));
    final resolvedInactive =
        t.isDark ? const Color(0x4DEBEBF5) : const Color(0x363C3C43);

    if (isSolid) {
      if (GrassBagGlassConfig.useKyantLiquidEngine) {
        return KyantLiquidSwitch(
          value: value,
          onChanged: onChanged,
          activeColor: resolvedActive,
          inactiveColor: resolvedInactive,
          tier: GrassBagGlassTier.solid,
          opticalStrength: resolveAmbientGlassOpticalStrength(context),
          reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
        );
      }
      return _GrassBagSolidSpringSwitch(
        value: value,
        onChanged: onChanged,
        activeColor: resolvedActive,
        inactiveColor: resolvedInactive,
      );
    }

    if (GrassBagAppleNativeUi.isApplePlatform) {
      return ValueListenableBuilder<bool>(
        valueListenable: GrassBagAppleNativeUi.enabled,
        builder: (ctx, _, __) {
          if (GrassBagAppleNativeUi.shouldUseAppleHigControls(ctx)) {
            return GrassBagUiAdapter.of(ctx).buildSwitch(
              ctx,
              value: value,
              onChanged: onChanged,
              tier: effectiveTier,
              activeColor: resolvedActive,
            );
          }
          return _buildNonAppleSwitch(
            ctx,
            t: t,
            effectiveTier: effectiveTier,
            resolvedActive: resolvedActive,
            resolvedInactive: resolvedInactive,
          );
        },
      );
    }

    return _buildNonAppleSwitch(
      context,
      t: t,
      effectiveTier: effectiveTier,
      resolvedActive: resolvedActive,
      resolvedInactive: resolvedInactive,
    );
  }

  Widget _buildNonAppleSwitch(
    BuildContext context, {
    required GrassBagTokens t,
    required GrassBagGlassTier effectiveTier,
    required Color resolvedActive,
    required Color resolvedInactive,
  }) {

    if (GrassBagGlassConfig.useWebOpticalLiquidEngine &&
        effectiveTier == GrassBagGlassTier.liquid) {
      return GrassBagWebLiquidSwitch(
        value: value,
        onChanged: onChanged,
        activeColor: resolvedActive,
        inactiveColor: resolvedInactive,
        opticalStrength: resolveAmbientGlassOpticalStrength(context),
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
      );
    }

    if (GrassBagGlassConfig.useKyantLiquidEngine) {
      return KyantLiquidSwitch(
        value: value,
        onChanged: onChanged,
        activeColor: resolvedActive,
        inactiveColor: resolvedInactive,
        tier: effectiveTier,
        opticalStrength: resolveAmbientGlassOpticalStrength(context),
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
      );
    }

    final lensQuality = effectiveTier == GrassBagGlassTier.liquid && !kIsWeb
        ? GlassQuality.premium
        : GlassQuality.standard;
    final inRefractiveGlass = _isInsideRefractiveGlass(context);
    final opticalStrength = resolveAmbientGlassOpticalStrength(context);
    final switchWidget = _GrassBagLensScope(
      tier: effectiveTier,
      child: GlassSwitch(
        value: value,
        onChanged: onChanged,
        activeColor: resolvedActive,
        inactiveColor: resolvedInactive,
        width: 60.0,
        height: 28.0,
        useOwnLayer: !inRefractiveGlass && effectiveTier == GrassBagGlassTier.liquid && !kIsWeb,
        quality: lensQuality,
        settings: _interactiveLensSettings(
          effectiveTier,
          refractiveIndex: 1.32,
          chromaticAberration: 0.10,
          opticalStrength: opticalStrength,
        ),
        enableHaptics: true,
      ),
    );
    if (onChanged == null) {
      // `GlassSwitch` already renders its own 50% disabled alpha and blocks lens lift when
      // `onChanged == null`; never wrap in an extra `Opacity(0.45)` SaveLayer!
      return IgnorePointer(child: switchWidget);
    }
    if (Scrollable.maybeOf(context) != null) {
      // Upstream `GlassSwitch` forces `DeviceGestureSettings(touchSlop: 3.0)`, which steals
      // vertical `ListView` scrolls on a 3.5px diagonal jitter and flips the switch on release!
      // Inside scrollables, enforce standard `kTouchSlop` (18.0) for both tap and horizontal drag
      // while letting `GlassSwitch` animate its spring liquid lens cleanly via `value` updates.
      return _ScrollSafeGlassSwitchGate(
        value: value,
        onChanged: onChanged!,
        child: IgnorePointer(child: switchWidget),
      );
    }
    return switchWidget;
  }
}

class _ScrollSafeGlassSwitchGate extends StatefulWidget {
  const _ScrollSafeGlassSwitchGate({
    required this.value,
    required this.onChanged,
    required this.child,
  });

  final bool value;
  final ValueChanged<bool> onChanged;
  final Widget child;

  @override
  State<_ScrollSafeGlassSwitchGate> createState() => _ScrollSafeGlassSwitchGateState();
}

class _ScrollSafeGlassSwitchGateState extends State<_ScrollSafeGlassSwitchGate> {
  double _dragDx = 0.0;

  @override
  Widget build(BuildContext context) {
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    return Semantics(
      toggled: widget.value,
      enabled: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          HapticFeedback.lightImpact();
          widget.onChanged(!widget.value);
        },
        onHorizontalDragStart: (_) {
          _dragDx = 0.0;
        },
        onHorizontalDragUpdate: (d) {
          _dragDx += isRtl ? -d.delta.dx : d.delta.dx;
        },
        onHorizontalDragEnd: (d) {
          final rawVx = d.primaryVelocity ?? 0.0;
          final vx = isRtl ? -rawVx : rawVx;
          bool? next;
          if (_dragDx >= 14.0 || (_dragDx >= 6.0 && vx > 280.0)) {
            next = true;
          } else if (_dragDx <= -14.0 || (_dragDx <= -6.0 && vx < -280.0)) {
            next = false;
          }
          _dragDx = 0.0;
          if (next != null && next != widget.value) {
            HapticFeedback.lightImpact();
            widget.onChanged(next);
          }
        },
        onHorizontalDragCancel: () {
          _dragDx = 0.0;
        },
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 60.0, minHeight: 36.0),
          child: Center(widthFactor: 1.0, heightFactor: 1.0, child: widget.child),
        ),
      ),
    );
  }
}

/// Spring-driven 1:1 draggable solid switch for `GrassBagGlassTier.solid`.
class _GrassBagSolidSpringSwitch extends StatefulWidget {
  const _GrassBagSolidSpringSwitch({
    required this.value,
    required this.onChanged,
    required this.activeColor,
    required this.inactiveColor,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final Color activeColor;
  final Color inactiveColor;

  @override
  State<_GrassBagSolidSpringSwitch> createState() =>
      _GrassBagSolidSpringSwitchState();
}

class _GrassBagSolidSpringSwitchState extends State<_GrassBagSolidSpringSwitch>
    with TickerProviderStateMixin {
  static const double _width = 60.0;
  static const double _height = 28.0;
  static const double _thumbW = 36.0;
  static const double _thumbPressedW = 42.0;
  static const double _thumbH = 24.0;
  static const double _pad = 2.0;
  static const double _runway = _width - _pad * 2 - _thumbW;

  late final SingleSpringController _spring;
  late final SingleSpringController _pressSpring;
  late final Listenable _combinedSpring;
  double? _dragPos;

  @override
  void initState() {
    super.initState();
    _spring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.smooth(duration: const Duration(milliseconds: 220)),
      initialValue: widget.value ? 1.0 : 0.0,
    );
    _pressSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.smooth(duration: const Duration(milliseconds: 130)),
      initialValue: 0.0,
    );
    _combinedSpring = Listenable.merge([_spring, _pressSpring]);
  }

  void _setPressed(bool next) {
    final target = (next && mounted && !GrassBagMotion.reduceMotion(context)) ? 1.0 : 0.0;
    if (mounted && GrassBagMotion.reduceMotion(context)) {
      _pressSpring.setValue(target);
    } else {
      _pressSpring.animateTo(target);
    }
  }

  double? _pendingDragVelocity;

  @override
  void didUpdateWidget(covariant _GrassBagSolidSpringSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value && _dragPos == null) {
      final carryVelocity = _pendingDragVelocity;
      _pendingDragVelocity = null;
      if (mounted && GrassBagMotion.reduceMotion(context)) {
        _spring.setValue(widget.value ? 1.0 : 0.0);
      } else {
        _spring.animateTo(
          widget.value ? 1.0 : 0.0,
          fromVelocity: carryVelocity,
        );
      }
    }
  }

  @override
  void dispose() {
    _pressSpring.dispose();
    _spring.dispose();
    super.dispose();
  }

  void _toggle(bool next, {double? dragVelocity}) {
    final cb = widget.onChanged;
    if (cb == null) return;
    GrassBagHaptics.selection();
    if (next == widget.value) {
      if (mounted && GrassBagMotion.reduceMotion(context)) {
        _spring.setValue(widget.value ? 1.0 : 0.0);
      } else {
        _spring.animateTo(widget.value ? 1.0 : 0.0, fromVelocity: dragVelocity);
      }
      return;
    }
    _pendingDragVelocity = dragVelocity;
    cb(next);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onChanged != null;
    final body = ListenableBuilder(
      listenable: _combinedSpring,
      builder: (context, _) {
        final rawT = _dragPos ?? _spring.value;
        final t = rawT.clamp(0.0, 1.0);
        final pressT = _pressSpring.value.clamp(0.0, 1.0);
        final activeThumbW = _thumbW + (_thumbPressedW - _thumbW) * pressT;
        final activeRunway = _width - _pad * 2 - activeThumbW;
        final trackColor = Color.lerp(widget.inactiveColor, widget.activeColor, t)!;
        final dx = _pad + activeRunway * rawT.clamp(-0.04, 1.04);
        return SizedBox(
          width: _width,
          height: _height,
          child: DecoratedBox(
            decoration: ShapeDecoration(
              color: trackColor,
              shape: const StadiumBorder(),
            ),
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned(
                  left: dx,
                  top: _pad,
                  child: Container(
                    width: activeThumbW,
                    height: _thumbH,
                    decoration: const ShapeDecoration(
                      color: Colors.white,
                      shape: StadiumBorder(),
                      shadows: [
                        BoxShadow(
                          color: Color(0x28000000),
                          blurRadius: 5,
                          offset: Offset(0, 1.5),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );

    return Semantics(
      toggled: widget.value,
      enabled: enabled,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: enabled ? (_) => _setPressed(true) : null,
        onTapUp: enabled ? (_) => _setPressed(false) : null,
        onTapCancel: enabled ? () => _setPressed(false) : null,
        onTap: enabled ? () => _toggle(!widget.value) : null,
        onHorizontalDragStart: enabled
            ? (_) {
                _setPressed(true);
                _dragPos = _spring.value.clamp(0.0, 1.0);
              }
            : null,
        onHorizontalDragUpdate: enabled
            ? (details) {
                final cur = (_dragPos ?? (widget.value ? 1.0 : 0.0)) +
                    details.delta.dx / _runway;
                _dragPos = cur.clamp(0.0, 1.0);
                _spring.setValue(_dragPos!);
              }
            : null,
        onHorizontalDragEnd: enabled
            ? (details) {
                _setPressed(false);
                final vx = details.primaryVelocity ?? 0.0;
                final pos = _dragPos ?? _spring.value;
                final startPos = widget.value ? 1.0 : 0.0;
                final traveled = (pos - startPos).abs() * _runway;
                _dragPos = null;
                final bool next;
                if (traveled >= 8.0 && vx > 280) {
                  next = true;
                } else if (traveled >= 8.0 && vx < -280) {
                  next = false;
                } else {
                  next = pos >= 0.5;
                }
                final normalizedVx = (vx / _runway).clamp(-10.0, 10.0);
                _toggle(next, dragVelocity: normalizedVx);
              }
            : null,
        onHorizontalDragCancel: enabled
            ? () {
                _setPressed(false);
                _dragPos = null;
                if (mounted && GrassBagMotion.reduceMotion(context)) {
                  _spring.setValue(widget.value ? 1.0 : 0.0);
                } else {
                  _spring.animateTo(widget.value ? 1.0 : 0.0);
                }
              }
            : null,
        child: enabled ? body : Opacity(opacity: 0.45, child: body),
      ),
    );
  }
}

/// Canonical UiUi Liquid Lens Segmented Control for GrassBag:
/// - Resting pill behind labels (`0` GPU shaders at rest)
/// - Touch-down, drag, or tap lifts a crystal-clear magnifying `LiquidLens` ON TOP of labels,
///   refracting the text directly beneath the finger with `12pt / 0.55` edge rubberband and
///   `220ms` minimum hang time!
class GrassBagLiquidSegmentedControl extends StatelessWidget {
  const GrassBagLiquidSegmentedControl({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
    this.tier,
    this.height = 40.0,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final GrassBagGlassTier? tier;
  final double height;

  @override
  Widget build(BuildContext context) {
    if (labels.isEmpty) return const SizedBox.shrink();
    final t = GrassBagTokens.of(context);
    final effectiveTier = resolveEffectiveGlassTier(
      context,
      tier ?? resolveAmbientGlassTier(context),
    );
    final safeIdx = selectedIndex.clamp(0, labels.length - 1);
    final bg = t.isDark ? const Color(0x38787880) : const Color(0x1B767680);
    final indicator = effectiveTier == GrassBagGlassTier.solid
        ? (t.isDark ? const Color(0xFF363E4F) : Colors.white)
        : (t.isDark ? const Color(0x36FFFFFF) : const Color(0xFFFFFFFF));
    final ambientStyle = DefaultTextStyle.of(context).style;
    final selectedStyle = TextStyle(
      fontFamily: ambientStyle.fontFamily,
      fontFamilyFallback: ambientStyle.fontFamilyFallback,
      fontSize: height <= 34 ? 12.5 : 13.0,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.15,
      fontFeatures: const [FontFeature.tabularFigures()],
      color: t.isDark ? Colors.white : t.text,
    );
    final unselectedStyle = TextStyle(
      fontFamily: ambientStyle.fontFamily,
      fontFamilyFallback: ambientStyle.fontFamilyFallback,
      fontSize: height <= 34 ? 12.5 : 13.0,
      fontWeight: FontWeight.w500,
      letterSpacing: -0.1,
      fontFeatures: const [FontFeature.tabularFigures()],
      color: t.text2,
    );

    if (labels.length >= 6) {
      return _GrassBagScrollableSolidSegmentedControl(
        labels: labels,
        selectedIndex: safeIdx,
        onSelected: (i) {
          if (i == safeIdx) return;
          HapticFeedback.selectionClick();
          onSelected(i);
        },
        height: height,
        bgColor: bg,
        indicatorColor: indicator,
        selectedStyle: selectedStyle,
        unselectedStyle: unselectedStyle,
      );
    }

    if (GrassBagGlassConfig.useWebOpticalLiquidEngine &&
        effectiveTier == GrassBagGlassTier.liquid) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: GrassBagWebLiquidSegmentedControl(
          labels: labels,
          selectedIndex: safeIdx,
          onSelected: onSelected,
          selectedStyle: selectedStyle,
          unselectedStyle: unselectedStyle,
          bgColor: bg,
          indicatorColor: indicator,
          height: height,
          opticalStrength: resolveAmbientGlassOpticalStrength(context),
          reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: KyantLiquidSegmentedControl(
        labels: labels,
        selectedIndex: safeIdx,
        onSelected: onSelected,
        selectedStyle: selectedStyle,
        unselectedStyle: unselectedStyle,
        bgColor: bg,
        indicatorColor: indicator,
        height: height,
        tier: effectiveTier,
        opticalStrength: resolveAmbientGlassOpticalStrength(context),
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
      ),
    );
  }
}

/// Authentic Apple iOS 27 [GlassSegmentedControl]:
/// - Genuine swipe/drag-to-select across segments with velocity-driven jelly squash & stretch
/// - Real 3D GPU refractive crystal lens (`ios27Indicator` + chromatic dispersion + concave pinch)
///   that physically magnifies & refracts segment labels on touch, tap, and drag
/// - Automatically uses [GlassSegmentedControl.scrollable] for `> 6` options and handles `1` option safely.
class GrassBagSegmentedControl extends StatelessWidget {
  const GrassBagSegmentedControl({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
    required this.tier,
    this.height = 40,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final GrassBagGlassTier tier;
  final double height;

  @override
  Widget build(BuildContext context) {
    if (labels.isEmpty) return const SizedBox.shrink();
    final t = GrassBagTokens.of(context);
    final effectiveTier = resolveEffectiveGlassTier(context, tier);
    final safeIdx = selectedIndex.clamp(0, labels.length - 1);
    final bg = t.isDark ? const Color(0x38787880) : const Color(0x1B767680);
    final indicator = t.isDark ? const Color(0x36FFFFFF) : const Color(0xFFFFFFFF);
    final solidIndicator = t.isDark ? const Color(0xFF363E4F) : Colors.white;
    final ambientStyle = DefaultTextStyle.of(context).style;
    final selectedStyle = TextStyle(
      fontFamily: ambientStyle.fontFamily,
      fontFamilyFallback: ambientStyle.fontFamilyFallback,
      fontSize: height <= 34 ? 12.5 : 13.0,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.15,
      fontFeatures: const [FontFeature.tabularFigures()],
      color: t.isDark ? Colors.white : t.text,
    );
    final unselectedStyle = TextStyle(
      fontFamily: ambientStyle.fontFamily,
      fontFamilyFallback: ambientStyle.fontFamilyFallback,
      fontSize: height <= 34 ? 12.5 : 13.0,
      fontWeight: FontWeight.w500,
      letterSpacing: -0.1,
      fontFeatures: const [FontFeature.tabularFigures()],
      color: t.text2,
    );

    if (labels.length == 1) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Container(
          height: height,
          padding: const EdgeInsets.all(2.5),
          decoration: ShapeDecoration(
            color: bg,
            shape: const StadiumBorder(),
          ),
          child: Container(
            alignment: Alignment.center,
            decoration: ShapeDecoration(
              color: effectiveTier == GrassBagGlassTier.solid ? solidIndicator : indicator,
              shape: const StadiumBorder(),
              shadows: t.isDark
                  ? null
                  : const [
                      BoxShadow(
                        color: Color(0x14000000),
                        blurRadius: 6,
                        offset: Offset(0, 1.5),
                      ),
                    ],
            ),
            child: Text(
              labels.first,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: selectedStyle,
            ),
          ),
        ),
      );
    }

    final isSolid = effectiveTier == GrassBagGlassTier.solid;
    final isFrosted = effectiveTier == GrassBagGlassTier.frosted || kIsWeb;
    void handleSelect(int i) {
      if (i == safeIdx) return;
      HapticFeedback.selectionClick();
      onSelected(i);
    }

    // In `Frosted` (`GlassQuality.standard`) tier with `>= 6` scrollable tabs, upstream
    // `GlassSegmentedControl.scrollable` paints an opaque 2D indicator shader ABOVE tab text
    // and unclipped outside `ClipRRect`. Route `>= 6` tabs in both Solid and Frosted tiers
    // to our clipped spring indicator bar so tab text stays razor-crisp and clipped!
    if (labels.length >= 6 && (isSolid || isFrosted)) {
      return _GrassBagScrollableSolidSegmentedControl(
        labels: labels,
        selectedIndex: safeIdx,
        onSelected: handleSelect,
        height: height,
        bgColor: bg,
        indicatorColor: isSolid ? solidIndicator : indicator,
        selectedStyle: selectedStyle,
        unselectedStyle: unselectedStyle,
      );
    }

    if (isSolid) {
      if (GrassBagGlassConfig.useKyantLiquidEngine) {
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: KyantLiquidSegmentedControl(
            labels: labels,
            selectedIndex: safeIdx,
            onSelected: handleSelect,
            selectedStyle: selectedStyle,
            unselectedStyle: unselectedStyle,
            bgColor: bg,
            indicatorColor: solidIndicator,
            height: height,
            tier: GrassBagGlassTier.solid,
            opticalStrength: resolveAmbientGlassOpticalStrength(context),
            reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
          ),
        );
      }
      return _GrassBagSolidSpringSegmentedControl(
        labels: labels,
        selectedIndex: safeIdx,
        onSelected: handleSelect,
        height: height,
        bgColor: bg,
        indicatorColor: solidIndicator,
        selectedStyle: selectedStyle,
        unselectedStyle: unselectedStyle,
      );
    }

    if (GrassBagAppleNativeUi.isApplePlatform) {
      return ValueListenableBuilder<bool>(
        valueListenable: GrassBagAppleNativeUi.enabled,
        builder: (ctx, _, __) {
          if (GrassBagAppleNativeUi.shouldUseAppleHigControls(ctx)) {
            return GrassBagUiAdapter.of(ctx).buildSegmentedControl(
              ctx,
              labels: labels,
              selectedIndex: safeIdx,
              onSelected: handleSelect,
              tier: effectiveTier,
              height: height,
            );
          }
          return _buildNonAppleSegmentedControl(
            ctx,
            t: t,
            effectiveTier: effectiveTier,
            safeIdx: safeIdx,
            handleSelect: handleSelect,
            bg: bg,
            indicator: indicator,
            selectedStyle: selectedStyle,
            unselectedStyle: unselectedStyle,
          );
        },
      );
    }

    return _buildNonAppleSegmentedControl(
      context,
      t: t,
      effectiveTier: effectiveTier,
      safeIdx: safeIdx,
      handleSelect: handleSelect,
      bg: bg,
      indicator: indicator,
      selectedStyle: selectedStyle,
      unselectedStyle: unselectedStyle,
    );
  }

  Widget _buildNonAppleSegmentedControl(
    BuildContext context, {
    required GrassBagTokens t,
    required GrassBagGlassTier effectiveTier,
    required int safeIdx,
    required ValueChanged<int> handleSelect,
    required Color bg,
    required Color indicator,
    required TextStyle selectedStyle,
    required TextStyle unselectedStyle,
  }) {

    if (GrassBagGlassConfig.useWebOpticalLiquidEngine &&
        effectiveTier == GrassBagGlassTier.liquid) {
      if (labels.length >= 6) {
        return _GrassBagScrollableSolidSegmentedControl(
          labels: labels,
          selectedIndex: safeIdx,
          onSelected: handleSelect,
          height: height,
          bgColor: bg,
          indicatorColor: indicator,
          selectedStyle: selectedStyle,
          unselectedStyle: unselectedStyle,
        );
      }
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: GrassBagWebLiquidSegmentedControl(
          labels: labels,
          selectedIndex: safeIdx,
          onSelected: handleSelect,
          selectedStyle: selectedStyle,
          unselectedStyle: unselectedStyle,
          bgColor: bg,
          indicatorColor: t.isDark ? indicator : Colors.white,
          height: height,
          opticalStrength: resolveAmbientGlassOpticalStrength(context),
          reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
        ),
      );
    }

    if (GrassBagGlassConfig.useKyantLiquidEngine) {
      if (labels.length >= 6) {
        return _GrassBagScrollableSolidSegmentedControl(
          labels: labels,
          selectedIndex: safeIdx,
          onSelected: handleSelect,
          height: height,
          bgColor: bg,
          indicatorColor: indicator,
          selectedStyle: selectedStyle,
          unselectedStyle: unselectedStyle,
        );
      }
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: KyantLiquidSegmentedControl(
          labels: labels,
          selectedIndex: safeIdx,
          onSelected: handleSelect,
          selectedStyle: selectedStyle,
          unselectedStyle: unselectedStyle,
          bgColor: bg,
          indicatorColor: t.isDark ? indicator : Colors.white,
          height: height,
          tier: effectiveTier,
          opticalStrength: resolveAmbientGlassOpticalStrength(context),
          reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
        ),
      );
    }

    final segments = [for (final label in labels) GlassSegment(label: label)];
    final lensQuality = effectiveTier == GrassBagGlassTier.liquid && !kIsWeb
        ? GlassQuality.premium
        : GlassQuality.standard;
    final inRefractiveGlass = _isInsideRefractiveGlass(context);
    final lensOwnLayer = !inRefractiveGlass && effectiveTier == GrassBagGlassTier.liquid && !kIsWeb;
    final opticalStrength = resolveAmbientGlassOpticalStrength(context);
    final lensSettings = _interactiveLensSettings(
      effectiveTier,
      refractiveIndex: 1.24,
      chromaticAberration: 0.03,
      opticalStrength: opticalStrength,
    );
    // In Light Mode, pass `indicatorColor: null` so `GlassSegmentedControl` restores Apple's
    // native `_RestingSelectionPillPainter` white pill with soft contact shadow instead of a flat slab!
    final glassIndicatorColor = t.isDark ? indicator : null;

    final control = labels.length >= 6
        ? GlassSegmentedControl.scrollable(
            segments: segments,
            selectedIndex: safeIdx,
            onSegmentSelected: handleSelect,
            height: height,
            borderRadius: GlassDefaults.capsuleRadius,
            useOwnLayer: lensOwnLayer,
            quality: lensQuality,
            backgroundColor: bg,
            indicatorColor: glassIndicatorColor,
            indicatorSettings: lensSettings,
            indicatorPinchStrength: 0.40,
            indicatorExpansion: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            selectedTextStyle: selectedStyle,
            unselectedTextStyle: unselectedStyle,
          )
        : _ThumbGatedSegmentedControlHost(
            segmentCount: segments.length,
            selectedIndex: safeIdx,
            onSelected: handleSelect,
            builder: (gatedOnSelected) => GlassSegmentedControl(
              segments: segments,
              selectedIndex: safeIdx,
              onSegmentSelected: gatedOnSelected,
              height: height,
              borderRadius: GlassDefaults.capsuleRadius,
              useOwnLayer: lensOwnLayer,
              quality: lensQuality,
              backgroundColor: bg,
              indicatorColor: glassIndicatorColor,
              indicatorSettings: lensSettings,
              indicatorPinchStrength: 0.40,
              indicatorExpansion: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
              selectedTextStyle: selectedStyle,
              unselectedTextStyle: unselectedStyle,
              glowColor: t.primaryHi.withValues(alpha: 0.22),
            ),
          );

    return Padding(
      // Keep identical vertical padding across Liquid, Frosted, and Solid tiers so
      // switching glass tiers NEVER causes a vertical layout jump!
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: _GrassBagLensScope(
        tier: effectiveTier,
        child: control,
      ),
    );
  }
}

/// Native iOS `UISegmentedControl` anti-misfire gesture gate around [GlassSegmentedControl]:
/// 1. Horizontal drag-to-scrub ONLY engages when pointer-down starts on the currently selected
///    segment (`±8dp`). Touching an unselected segment while scrolling a vertical sheet/page
///    (e.g. `思考深度` in Model Sheet / Model Config) NEVER steals the scroll or teleports the thumb!
/// 2. Clean stationary taps (`< kTouchSlop`) on any unselected segment select it crisply.
/// 3. Suppresses upstream `GlassSegmentedControl._onDragCancel()`'s accidental commit on cancelled/vertical drags.
class _ThumbGatedSegmentedControlHost extends StatefulWidget {
  const _ThumbGatedSegmentedControlHost({
    required this.segmentCount,
    required this.selectedIndex,
    required this.onSelected,
    required this.builder,
  });

  final int segmentCount;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final Widget Function(ValueChanged<int> gatedOnSelected) builder;

  @override
  State<_ThumbGatedSegmentedControlHost> createState() =>
      _ThumbGatedSegmentedControlHostState();
}

class _ThumbGatedSegmentedControlHostState extends State<_ThumbGatedSegmentedControlHost> {
  int? _activePointer;
  int _lastDownPointer = -1;
  int _lastCommittedPointer = -2;
  Offset _downLocalPos = Offset.zero;
  bool _blockInnerDrag = false;
  bool _suppressInnerCommit = false;

  int _indexAt(double localDx, double width, bool isRtl) {
    if (width <= 0 || widget.segmentCount <= 1) return 0;
    final segW = width / widget.segmentCount;
    final raw = (localDx / segW).floor().clamp(0, widget.segmentCount - 1);
    return isRtl ? (widget.segmentCount - 1 - raw) : raw;
  }

  bool _isWithinSelectedThumb(double localDx, double width, bool isRtl) {
    if (width <= 0 || widget.segmentCount <= 1) return true;
    final segW = width / widget.segmentCount;
    final visualIdx = isRtl
        ? (widget.segmentCount - 1 - widget.selectedIndex)
        : widget.selectedIndex;
    final left = visualIdx * segW - 8.0;
    final right = (visualIdx + 1) * segW + 8.0;
    return localDx >= left && localDx <= right;
  }

  void _handleInnerSelected(int idx) {
    if (_suppressInnerCommit || _lastCommittedPointer == _lastDownPointer) return;
    _lastCommittedPointer = _lastDownPointer;
    widget.onSelected(idx);
  }

  @override
  Widget build(BuildContext context) {
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    return LayoutBuilder(
      builder: (ctx, constraints) {
        final totalW = constraints.maxWidth;
        return Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (e) {
            if (_activePointer != null) return;
            _activePointer = e.pointer;
            _lastDownPointer = e.pointer;
            _downLocalPos = e.localPosition;
            _suppressInnerCommit = false;
            final onThumb = _isWithinSelectedThumb(e.localPosition.dx, totalW, isRtl);
            if (_blockInnerDrag != !onThumb) {
              setState(() => _blockInnerDrag = !onThumb);
            }
          },
          onPointerMove: (e) {
            if (_activePointer != e.pointer || _blockInnerDrag) return;
            final delta = e.localPosition - _downLocalPos;
            // If user started on the active thumb inside a vertical scrollable and clearly
            // swiped vertically, suppress upstream's `_onDragCancel` selection commit!
            if ( delta.dy.abs() > 18.0 && delta.dy.abs() > delta.dx.abs() * 1.25) {
              _suppressInnerCommit = true;
            }
          },
          onPointerUp: (e) {
            if (_activePointer != e.pointer) return;
            _activePointer = null;
          },
          onPointerCancel: (e) {
            if (_activePointer != e.pointer) return;
            _activePointer = null;
            _suppressInnerCommit = true;
            if (_blockInnerDrag && mounted) {
              setState(() => _blockInnerDrag = false);
            }
          },
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTapUp: _blockInnerDrag
                ? (d) {
                    final idx = _indexAt(d.localPosition.dx, totalW, isRtl);
                    if (_blockInnerDrag && mounted) {
                      setState(() => _blockInnerDrag = false);
                    }
                    if (_lastCommittedPointer == _lastDownPointer) return;
                    _lastCommittedPointer = _lastDownPointer;
                    widget.onSelected(idx);
                  }
                : null,
            onTapCancel: _blockInnerDrag
                ? () {
                    if (_blockInnerDrag && mounted) {
                      setState(() => _blockInnerDrag = false);
                    }
                  }
                : null,
            child: IgnorePointer(
              ignoring: _blockInnerDrag,
              child: widget.builder(_handleInnerSelected),
            ),
          ),
        );
      },
    );
  }
}

/// Spring-driven scrollable segmented control for `>= 6` tabs in `GrassBagGlassTier.solid`
/// with a smoothly sliding indicator pill, auto-centering scroll, and subtle right-edge fade cue.
class _GrassBagScrollableSolidSegmentedControl extends StatefulWidget {
  const _GrassBagScrollableSolidSegmentedControl({
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
    required this.height,
    required this.bgColor,
    required this.indicatorColor,
    required this.selectedStyle,
    required this.unselectedStyle,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final double height;
  final Color bgColor;
  final Color indicatorColor;
  final TextStyle selectedStyle;
  final TextStyle unselectedStyle;

  @override
  State<_GrassBagScrollableSolidSegmentedControl> createState() =>
      _GrassBagScrollableSolidSegmentedControlState();
}

class _GrassBagScrollableSolidSegmentedControlState
    extends State<_GrassBagScrollableSolidSegmentedControl>
    with TickerProviderStateMixin {
  final ScrollController _scrollCtrl = ScrollController();
  final GlobalKey _rowKey = GlobalKey();
  late List<GlobalKey> _itemKeys;
  late final SingleSpringController _leftSpring;
  late final SingleSpringController _widthSpring;
  bool _hasMeasured = false;
  bool _canScrollLeft = false;
  bool _canScrollRight = false;

  @override
  void initState() {
    super.initState();
    _itemKeys = List<GlobalKey>.generate(widget.labels.length, (_) => GlobalKey());
    _leftSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.smooth(duration: const Duration(milliseconds: 220)),
      initialValue: 0.0,
    );
    _widthSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.smooth(duration: const Duration(milliseconds: 220)),
      initialValue: 0.0,
    );
    _scrollCtrl.addListener(_updateScrollAffordance);
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncIndicator(animate: false));
  }

  @override
  void didUpdateWidget(covariant _GrassBagScrollableSolidSegmentedControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.labels.length != widget.labels.length) {
      _itemKeys = List<GlobalKey>.generate(widget.labels.length, (_) => GlobalKey());
      _hasMeasured = false;
    }
    if (oldWidget.selectedIndex != widget.selectedIndex ||
        oldWidget.labels.length != widget.labels.length) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncIndicator(animate: true));
    }
  }

  void _updateScrollAffordance() {
    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    final nextLeft = pos.maxScrollExtent > 2.0 && pos.pixels > 2.0;
    final nextRight = pos.maxScrollExtent > 2.0 && pos.pixels < pos.maxScrollExtent - 2.0;
    if ((nextLeft != _canScrollLeft || nextRight != _canScrollRight) && mounted) {
      setState(() {
        _canScrollLeft = nextLeft;
        _canScrollRight = nextRight;
      });
    }
  }

  void _syncIndicator({required bool animate}) {
    if (!mounted) return;
    _updateScrollAffordance();
    final idx = widget.selectedIndex.clamp(0, _itemKeys.length - 1);
    final rowBox = _rowKey.currentContext?.findRenderObject() as RenderBox?;
    final itemBox = _itemKeys[idx].currentContext?.findRenderObject() as RenderBox?;
    if (rowBox == null || itemBox == null || !rowBox.hasSize || !itemBox.hasSize) return;
    final offset = itemBox.localToGlobal(Offset.zero, ancestor: rowBox);
    final targetLeft = offset.dx;
    final targetWidth = itemBox.size.width;
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    if (!animate || !_hasMeasured || reduceMotion) {
      _leftSpring.setValue(targetLeft);
      _widthSpring.setValue(targetWidth);
    } else {
      _leftSpring.animateTo(targetLeft);
      _widthSpring.animateTo(targetWidth);
    }
    if (!_hasMeasured) {
      setState(() => _hasMeasured = true);
    }
    if (_scrollCtrl.hasClients && _scrollCtrl.position.maxScrollExtent > 0) {
      final viewportW = _scrollCtrl.position.viewportDimension;
      final desired = (targetLeft + targetWidth / 2 - viewportW / 2)
          .clamp(0.0, _scrollCtrl.position.maxScrollExtent);
      if (reduceMotion) {
        _scrollCtrl.jumpTo(desired);
      } else {
        _scrollCtrl.animateTo(
          desired,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      }
    }
  }

  @override
  void dispose() {
    _scrollCtrl.removeListener(_updateScrollAffordance);
    _scrollCtrl.dispose();
    _leftSpring.dispose();
    _widthSpring.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final pillRadius = (widget.height - 5) / 2;
    final trackColor = t.isDark
        ? Colors.white.withValues(alpha: 0.085)
        : Colors.white.withValues(alpha: 0.50);
    final trackBorder = t.isDark
        ? Colors.white.withValues(alpha: 0.14)
        : Colors.white.withValues(alpha: 0.80);
    final activePillColor = t.isDark
        ? Colors.white.withValues(alpha: 0.20)
        : Colors.white.withValues(alpha: 0.94);

    final scrollView = SingleChildScrollView(
      controller: _scrollCtrl,
      scrollDirection: Axis.horizontal,
      physics: const BouncingScrollPhysics(),
      child: Stack(
        key: _rowKey,
        children: [
          if (_hasMeasured)
            ListenableBuilder(
              listenable: Listenable.merge([_leftSpring, _widthSpring]),
              builder: (_, __) => Positioned(
                left: _leftSpring.value,
                top: 0,
                bottom: 0,
                width: math.max(0.0, _widthSpring.value),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: activePillColor,
                    borderRadius: BorderRadius.circular(pillRadius),
                    border: Border.all(
                      color: t.isDark
                          ? Colors.white.withValues(alpha: 0.22)
                          : Colors.white.withValues(alpha: 0.96),
                      width: 0.5,
                    ),
                    boxShadow: t.isDark
                        ? const [
                            BoxShadow(
                              color: Color(0x16000000),
                              blurRadius: 5,
                              offset: Offset(0, 1),
                            ),
                          ]
                        : const [
                            BoxShadow(
                              color: Color(0x0A0E223A),
                              blurRadius: 6,
                              offset: Offset(0, 1),
                            ),
                          ],
                  ),
                ),
              ),
            ),
          Row(
            children: [
              for (var i = 0; i < widget.labels.length; i++)
                Builder(
                  builder: (itemContext) {
                    final tp = TextPainter(
                      text: TextSpan(
                        text: widget.labels[i],
                        style: widget.selectedStyle,
                      ),
                      maxLines: 1,
                      textDirection: Directionality.of(itemContext),
                      textScaler: MediaQuery.textScalerOf(itemContext),
                    )..layout();
                    final boldWidth = tp.width.ceilToDouble();
                    tp.dispose();
                    return Semantics(
                      button: true,
                      selected: i == widget.selectedIndex,
                      label: widget.labels[i],
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => widget.onSelected(i),
                        child: Container(
                          key: _itemKeys[i],
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          alignment: Alignment.center,
                          child: ConstrainedBox(
                            constraints: BoxConstraints(minWidth: boldWidth),
                            child: Center(
                              widthFactor: 1.0,
                              child: Text(
                                widget.labels[i],
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: i == widget.selectedIndex
                                    ? widget.selectedStyle
                                    : widget.unselectedStyle,
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
            ],
          ),
        ],
      ),
    );

    final maskedScrollView = (_canScrollLeft || _canScrollRight)
        ? ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (bounds) {
              final w = bounds.width <= 1.0 ? 1.0 : bounds.width;
              final fadeFrac = (20.0 / w).clamp(0.02, 0.16);
              return LinearGradient(
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                colors: [
                  _canScrollLeft ? Colors.transparent : Colors.white,
                  Colors.white,
                  Colors.white,
                  _canScrollRight ? Colors.transparent : Colors.white,
                ],
                stops: [
                  0.0,
                  _canScrollLeft ? fadeFrac : 0.0,
                  _canScrollRight ? (1.0 - fadeFrac) : 1.0,
                  1.0,
                ],
              ).createShader(bounds);
            },
            child: scrollView,
          )
        : scrollView;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: trackColor,
          borderRadius: BorderRadius.circular(widget.height / 2),
          border: Border.all(color: trackBorder, width: 0.5),
        ),
        child: Container(
          height: widget.height,
          padding: const EdgeInsets.all(2.5),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(pillRadius),
            child: maskedScrollView,
          ),
        ),
      ),
    );
  }
}

/// Spring-driven 1:1 continuous-drag segmented control for `GrassBagGlassTier.solid`.
class _GrassBagSolidSpringSegmentedControl extends StatefulWidget {
  const _GrassBagSolidSpringSegmentedControl({
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
    required this.height,
    required this.bgColor,
    required this.indicatorColor,
    required this.selectedStyle,
    required this.unselectedStyle,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final double height;
  final Color bgColor;
  final Color indicatorColor;
  final TextStyle selectedStyle;
  final TextStyle unselectedStyle;

  @override
  State<_GrassBagSolidSpringSegmentedControl> createState() =>
      _GrassBagSolidSpringSegmentedControlState();
}

class _GrassBagSolidSpringSegmentedControlState
    extends State<_GrassBagSolidSpringSegmentedControl>
    with SingleTickerProviderStateMixin {
  late final SingleSpringController _spring;
  double? _dragIndex;
  bool _dragStartedOnThumb = false;
  int? _lastHapticIdx;

  @override
  void initState() {
    super.initState();
    _spring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.smooth(
        duration: const Duration(milliseconds: 220),
      ),
      initialValue: widget.selectedIndex.toDouble(),
    );
  }

  @override
  void didUpdateWidget(covariant _GrassBagSolidSpringSegmentedControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selectedIndex != widget.selectedIndex && _dragIndex == null) {
      if (mounted && GrassBagMotion.reduceMotion(context)) {
        _spring.setValue(widget.selectedIndex.toDouble());
      } else {
        _spring.animateTo(widget.selectedIndex.toDouble());
      }
    }
  }

  @override
  void dispose() {
    _spring.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final count = widget.labels.length;
    final maxIdx = (count - 1).toDouble();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Container(
        height: widget.height,
        padding: const EdgeInsets.all(2.5),
        decoration: BoxDecoration(
          color: widget.bgColor,
          borderRadius: BorderRadius.circular(widget.height / 2),
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final segW = constraints.maxWidth / count;
            final selLeft = widget.selectedIndex * segW - 8.0;
            final selRight = (widget.selectedIndex + 1) * segW + 8.0;
            return Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: (e) {
                _dragStartedOnThumb =
                    segW > 0 && e.localPosition.dx >= selLeft && e.localPosition.dx <= selRight;
              },
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onHorizontalDragStart: (details) {
                  if (segW <= 0 || !_dragStartedOnThumb) {
                    _dragIndex = null;
                    return;
                  }
                  final start = widget.selectedIndex.toDouble().clamp(0.0, maxIdx);
                  _dragIndex = start;
                  _lastHapticIdx = widget.selectedIndex;
                  _spring.setValue(start);
                },
                onHorizontalDragUpdate: (details) {
                  if (segW <= 0 || _dragIndex == null) return;
                  final next = (_dragIndex! + details.delta.dx / segW)
                      .clamp(-0.08, maxIdx + 0.08);
                  _dragIndex = next;
                  _spring.setValue(next);
                  final snapped = next.round().clamp(0, count - 1);
                  if (snapped != _lastHapticIdx) {
                    _lastHapticIdx = snapped;
                    HapticFeedback.selectionClick();
                  }
                },
                onHorizontalDragEnd: (details) {
                  if (_dragIndex == null) return;
                  final pos = _dragIndex!;
                  final vxSeg = segW > 0 ? (details.primaryVelocity ?? 0.0) / segW : 0.0;
                  final projected = (pos + vxSeg * 0.06).round().clamp(0, count - 1);
                  _dragIndex = null;
                  _lastHapticIdx = null;
                  if (projected != widget.selectedIndex) {
                    widget.onSelected(projected);
                  }
                  if (mounted && GrassBagMotion.reduceMotion(context)) {
                    _spring.setValue(projected.toDouble());
                  } else {
                    _spring.animateTo(projected.toDouble(), fromVelocity: vxSeg.clamp(-8.0, 8.0));
                  }
                },
                onHorizontalDragCancel: () {
                  _dragIndex = null;
                  _lastHapticIdx = null;
                  if (mounted && GrassBagMotion.reduceMotion(context)) {
                    _spring.setValue(widget.selectedIndex.toDouble());
                  } else {
                    _spring.animateTo(widget.selectedIndex.toDouble());
                  }
                },
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  ListenableBuilder(
                    listenable: _spring,
                    builder: (context, thumb) {
                      final cur = (_dragIndex ?? _spring.value).clamp(-0.06, maxIdx + 0.06);
                      final stretch = _dragIndex != null ? 1.03 : 1.0;
                      return Positioned(
                        left: segW * cur,
                        top: 0,
                        bottom: 0,
                        width: segW,
                        child: Transform.scale(
                          scaleX: stretch,
                          scaleY: _dragIndex != null ? 0.96 : 1.0,
                          child: thumb,
                        ),
                      );
                    },
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: widget.indicatorColor,
                        borderRadius: BorderRadius.circular((widget.height - 5) / 2),
                        border: t.isDark
                            ? Border.all(
                                color: Colors.white.withValues(alpha: 0.12),
                                width: 0.6,
                              )
                            : null,
                        boxShadow: t.isDark
                            ? const [
                                BoxShadow(
                                  color: Color(0x28000000),
                                  blurRadius: 6,
                                  offset: Offset(0, 1.5),
                                ),
                              ]
                            : const [
                                BoxShadow(
                                  color: Color(0x16000000),
                                  blurRadius: 6,
                                  offset: Offset(0, 1.5),
                                ),
                              ],
                      ),
                    ),
                  ),
                  Row(
                    children: [
                      for (var i = 0; i < count; i++)
                        Expanded(
                          child: Semantics(
                            button: true,
                            selected: i == widget.selectedIndex,
                            label: widget.labels[i],
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => widget.onSelected(i),
                              child: Center(
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 4),
                                  child: Text(
                                    widget.labels[i],
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: i == widget.selectedIndex
                                        ? widget.selectedStyle
                                        : widget.unselectedStyle,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            );
          },
        ),
      ),
    );
  }
}

/// Canonical UiUi Liquid Lens Slider for GrassBag:
/// - `6dp` capsule track + `37×24` resting pill thumb -> `1.55×` lifted crystal-clear magnifying
///   droplet with velocity stretch, over-drag elastic track stretch & squish (`12pt / 0.55`),
///   boundary haptics, and Liquid / Frosted / Solid + `disableAnimations` support!
class GrassBagLiquidSlider extends StatelessWidget {
  const GrassBagLiquidSlider({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.onChangeEnd,
    this.divisions,
    this.activeColor,
    this.inactiveColor,
    this.tier,
  });

  final double value;
  final double min;
  final double max;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeEnd;
  final int? divisions;
  final Color? activeColor;
  final Color? inactiveColor;
  final GrassBagGlassTier? tier;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final resolvedTier = resolveEffectiveGlassTier(
      context,
      tier ?? resolveAmbientGlassTier(context),
    );
    final safeMax = max > min ? max : min + 1.0;
    final clampedVal = value.clamp(min, safeMax);
    final rawActive = activeColor ?? t.primary;
    final resolvedActive = (t.isDark && rawActive.computeLuminance() > 0.65)
        ? Color.lerp(rawActive, t.cardSolid, 0.30)!
        : rawActive;
    final resolvedInactive =
        inactiveColor ?? (t.isDark ? const Color(0x38FFFFFF) : const Color(0x200F172A));

    if (GrassBagGlassConfig.useWebOpticalLiquidEngine &&
        resolvedTier == GrassBagGlassTier.liquid) {
      return GrassBagWebLiquidSlider(
        value: clampedVal,
        min: min,
        max: safeMax,
        divisions: divisions,
        activeColor: resolvedActive,
        inactiveColor: resolvedInactive,
        opticalStrength: resolveAmbientGlassOpticalStrength(context),
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
        onChanged: onChanged,
        onChangeEnd: onChangeEnd,
      );
    }

    return KyantLiquidSlider(
      value: clampedVal,
      min: min,
      max: safeMax,
      divisions: divisions,
      activeColor: resolvedActive,
      inactiveColor: resolvedInactive,
      tier: resolvedTier,
      opticalStrength: resolveAmbientGlassOpticalStrength(context),
      reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
      onChanged: onChanged,
      onChangeEnd: onChangeEnd,
    );
  }
}

/// Authentic Apple iOS 27 [GlassSlider]:
/// - `6dp` capsule track + elongated pill thumb that lifts into a live 3D GPU `_UILiquidLensView`
///   crystal lens with velocity-driven jelly squash & stretch and prismatic edge dispersion!
class GrassBagGlassSlider extends StatelessWidget {
  const GrassBagGlassSlider({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.onChangeEnd,
    this.divisions,
    this.activeColor,
    this.tier,
  });

  final double value;
  final double min;
  final double max;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeEnd;
  final int? divisions;
  final Color? activeColor;
  final GrassBagGlassTier? tier;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final resolvedTier = resolveEffectiveGlassTier(
      context,
      tier ?? resolveAmbientGlassTier(context),
    );
    final enabled = onChanged != null;
    final isSolid = resolvedTier == GrassBagGlassTier.solid;
    final safeMax = max > min ? max : min + 1.0;
    final clampedVal = value.clamp(min, safeMax);
    final rawActive = activeColor ?? t.primary;
    final resolvedActive = (t.isDark && rawActive.computeLuminance() > 0.65)
        ? Color.lerp(rawActive, t.cardSolid, 0.30)!
        : rawActive;
    final resolvedInactive =
        t.isDark ? const Color(0x38FFFFFF) : const Color(0x200F172A);

    if (isSolid) {
      if (GrassBagGlassConfig.useKyantLiquidEngine) {
        return KyantLiquidSlider(
          value: clampedVal,
          min: min,
          max: safeMax,
          divisions: divisions,
          activeColor: resolvedActive,
          inactiveColor: resolvedInactive,
          tier: GrassBagGlassTier.solid,
          opticalStrength: resolveAmbientGlassOpticalStrength(context),
          reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
          onChanged: onChanged,
          onChangeEnd: onChangeEnd,
        );
      }
      final solidSlider = SizedBox(
        height: 44.0,
        child: _GrassBagSolidHapticSlider(
          value: clampedVal,
          min: min,
          max: safeMax,
          divisions: divisions,
          activeColor: resolvedActive,
          inactiveColor: resolvedInactive,
          onChanged: onChanged,
          onChangeEnd: onChangeEnd,
        ),
      );
      if (enabled) return solidSlider;
      return IgnorePointer(
        child: Opacity(opacity: 0.45, child: solidSlider),
      );
    }

    if (GrassBagAppleNativeUi.isApplePlatform) {
      return ValueListenableBuilder<bool>(
        valueListenable: GrassBagAppleNativeUi.enabled,
        builder: (ctx, _, __) {
          if (GrassBagAppleNativeUi.shouldUseAppleHigControls(ctx)) {
            return GrassBagUiAdapter.of(ctx).buildSlider(
              ctx,
              value: clampedVal,
              min: min,
              max: safeMax,
              divisions: divisions,
              activeColor: resolvedActive,
              tier: resolvedTier,
              onChanged: onChanged,
              onChangeEnd: onChangeEnd,
            );
          }
          return _buildNonAppleSlider(
            ctx,
            t: t,
            resolvedTier: resolvedTier,
            clampedVal: clampedVal,
            safeMax: safeMax,
            enabled: enabled,
            resolvedActive: resolvedActive,
            resolvedInactive: resolvedInactive,
          );
        },
      );
    }

    return _buildNonAppleSlider(
      context,
      t: t,
      resolvedTier: resolvedTier,
      clampedVal: clampedVal,
      safeMax: safeMax,
      enabled: enabled,
      resolvedActive: resolvedActive,
      resolvedInactive: resolvedInactive,
    );
  }

  Widget _buildNonAppleSlider(
    BuildContext context, {
    required GrassBagTokens t,
    required GrassBagGlassTier resolvedTier,
    required double clampedVal,
    required double safeMax,
    required bool enabled,
    required Color resolvedActive,
    required Color resolvedInactive,
  }) {

    if (GrassBagGlassConfig.useWebOpticalLiquidEngine &&
        resolvedTier == GrassBagGlassTier.liquid) {
      return GrassBagWebLiquidSlider(
        value: clampedVal,
        min: min,
        max: safeMax,
        divisions: divisions,
        activeColor: resolvedActive,
        inactiveColor: resolvedInactive,
        opticalStrength: resolveAmbientGlassOpticalStrength(context),
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
        onChanged: onChanged,
        onChangeEnd: onChangeEnd,
      );
    }

    if (GrassBagGlassConfig.useKyantLiquidEngine) {
      return KyantLiquidSlider(
        value: clampedVal,
        min: min,
        max: safeMax,
        divisions: divisions,
        activeColor: resolvedActive,
        inactiveColor: resolvedInactive,
        tier: resolvedTier,
        opticalStrength: resolveAmbientGlassOpticalStrength(context),
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
        onChanged: onChanged,
        onChangeEnd: onChangeEnd,
      );
    }

    final lensQuality = resolvedTier == GrassBagGlassTier.liquid && !kIsWeb
        ? GlassQuality.premium
        : GlassQuality.standard;
    final inRefractiveGlass = _isInsideRefractiveGlass(context);
    final opticalStrength = resolveAmbientGlassOpticalStrength(context);
    const thumbRadius = 14.0;
    final inScrollable = Scrollable.maybeOf(context) != null;
    final slider = SizedBox(
      height: 44.0,
      child: _GrassBagLensScope(
        tier: resolvedTier,
        child: LayoutBuilder(
          builder: (ctx, constraints) {
            double resolveValueAt(Offset localPosition) {
              final trackW = constraints.maxWidth - (thumbRadius * 2);
              if (trackW <= 0) return clampedVal;
              final isRtl = Directionality.of(ctx) == TextDirection.rtl;
              final rawNorm = ((localPosition.dx - thumbRadius) / trackW).clamp(0.0, 1.0);
              final norm = isRtl ? 1.0 - rawNorm : rawNorm;
              var next = min + norm * (safeMax - min);
              if (divisions != null && divisions! > 0) {
                final step = (safeMax - min) / divisions!;
                next = ((next - min) / step).round() * step + min;
              }
              return next.clamp(min, safeMax);
            }

            void handleTapAt(Offset localPosition) {
              if (!enabled) return;
              final next = resolveValueAt(localPosition);
              HapticFeedback.selectionClick();
              onChanged?.call(next);
              onChangeEnd?.call(next);
            }

            // Inside vertical scrollables, upstream `GlassSlider` overrides `touchSlop: 4.0`,
            // stealing vertical page scrolls on 4px horizontal wobble. Enforce standard `kTouchSlop`
            // (18.0) via our outer `GestureDetector` while keeping standalone sliders unmediated!
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTapUp: enabled ? (d) => handleTapAt(d.localPosition) : null,
              onHorizontalDragStart: (enabled && inScrollable)
                  ? (d) => onChanged?.call(resolveValueAt(d.localPosition))
                  : null,
              onHorizontalDragUpdate: (enabled && inScrollable)
                  ? (d) => onChanged?.call(resolveValueAt(d.localPosition))
                  : null,
              onHorizontalDragEnd: (enabled && inScrollable)
                  ? (_) => onChangeEnd?.call(value.clamp(min, safeMax))
                  : null,
              child: IgnorePointer(
                ignoring: inScrollable,
                child: GlassSlider(
                value: clampedVal,
                min: min,
                max: safeMax,
                divisions: divisions,
                onChanged: onChanged,
                onChangeEnd: onChangeEnd,
                activeColor: enabled
                    ? resolvedActive
                    : resolvedActive.withValues(alpha: resolvedActive.a * 0.45),
                inactiveColor: enabled
                    ? resolvedInactive
                    : resolvedInactive.withValues(alpha: resolvedInactive.a * 0.55),
                thumbColor: enabled
                    ? CupertinoColors.white
                    : CupertinoColors.white.withValues(alpha: 0.55),
                trackHeight: 6.0,
                thumbRadius: thumbRadius,
                useOwnLayer: !inRefractiveGlass && resolvedTier == GrassBagGlassTier.liquid && !kIsWeb,
                quality: lensQuality,
                // Keep lifted slider droplet IOR <= 1.12 (Apple ios27Indicator slider calibration)
                // so the 6pt track refracts crisply without folding/double-mirroring inside the thumb!
                settings: resolvedTier == GrassBagGlassTier.liquid && !kIsWeb
                    ? LiquidGlassSettings.ios27Indicator.copyWith(
                        lensModel: GlassLensModel.paraxial,
                        refractiveIndex: (1.07 + 0.05 * opticalStrength).clamp(1.07, 1.12),
                        chromaticAberration: GrassBagGlassConfig.scaleChromatic(
                          opticalStrength,
                          0.015,
                          0.045,
                        ),
                        lightIntensity: 0.0,
                        ambientStrength: 0.0,
                        fresnelStrength: 0.0,
                        rimLight: 0.88,
                        rimShade: 0.20,
                       )
                     : LiquidGlassSettings.ios27Indicator.copyWith(
                         lensModel: GlassLensModel.paraxial,
                         refractiveIndex: 1.07,
                         chromaticAberration: 0.0,
                       ),
                ),
              ),
            );
          },
        ),
      ),
    );
    if (enabled) return slider;
    // Never wrap live `GlassSlider` in `Opacity(0.45)` (which opens an offscreen SaveLayer
    // and shifts Impeller `FlutterFragCoord()` by the subpass screen origin!).
    return IgnorePointer(child: slider);
  }
}

class _GrassBagSolidHapticSlider extends StatefulWidget {
  const _GrassBagSolidHapticSlider({
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.activeColor,
    required this.inactiveColor,
    required this.onChanged,
    required this.onChangeEnd,
  });

  final double value;
  final double min;
  final double max;
  final int? divisions;
  final Color activeColor;
  final Color inactiveColor;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeEnd;

  @override
  State<_GrassBagSolidHapticSlider> createState() => _GrassBagSolidHapticSliderState();
}

class _GrassBagSolidHapticSliderState extends State<_GrassBagSolidHapticSlider> {
  int? _lastTick;

  void _handleChanged(double next) {
    final divs = widget.divisions;
    if (divs != null && divs > 0 && widget.max > widget.min) {
      final tick = ((next - widget.min) / (widget.max - widget.min) * divs).round();
      if (_lastTick != null && _lastTick != tick) {
        GrassBagHaptics.selection();
      }
      _lastTick = tick;
    }
    widget.onChanged?.call(next);
  }

  @override
  Widget build(BuildContext context) {
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackHeight: 6.0,
        activeTrackColor: widget.activeColor,
        inactiveTrackColor: widget.inactiveColor,
        thumbColor: Colors.white,
        overlayColor: widget.activeColor.withValues(alpha: 0.16),
        thumbShape: const _GrassBagSolidPillSliderThumbShape(),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 14.0),
        tickMarkShape: SliderTickMarkShape.noTickMark,
      ),
      child: Slider(
        value: widget.value,
        min: widget.min,
        max: widget.max,
        divisions: widget.divisions,
        onChanged: widget.onChanged != null ? _handleChanged : null,
        onChangeEnd: (v) {
          _lastTick = null;
          widget.onChangeEnd?.call(v);
        },
      ),
    );
  }
}

class _GrassBagSolidPillSliderThumbShape extends SliderComponentShape {
  const _GrassBagSolidPillSliderThumbShape();

  static const double _width = 30.0;
  static const double _height = 20.0;

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) => const Size(_width, _height);

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    final canvas = context.canvas;
    final rect = Rect.fromCenter(center: center, width: _width, height: _height);
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(_height / 2));
    final shadowPath = Path()..addRRect(rrect);
    canvas.drawShadow(shadowPath, const Color(0x40000000), 3.0, true);
    canvas.drawRRect(
      rrect,
      Paint()..color = sliderTheme.thumbColor ?? Colors.white,
    );
    canvas.drawRRect(
      rrect,
      Paint()
        ..color = const Color(0x1A000000)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.6,
    );
  }
}

/// Bespoke Apple iOS 26 / macOS Tahoe translucent luminous grouped section platter:
/// - Replaces harsh opaque `#1C1C1E` slabs in Dark Mode with a soft luminous cool-slate
///   frosted veil that harmonizes seamlessly with the ocean-slate aurora backdrop!
/// - Continuous `24pt` superellipse silhouette (`ClipRSuperellipse`), hairline specular rim,
///   auto-indented `0.5px` dividers, and zero sharp Material press rectangles.
/// - Safe for `GlassSwitch` lifted lenses (zero shader nesting at rest!).
class GrassBagGroupedSection extends StatelessWidget {
  const GrassBagGroupedSection({
    super.key,
    required this.children,
    this.header,
    this.footer,
    this.margin = EdgeInsets.zero,
    this.dividerIndent,
    this.clipBehavior = Clip.none,
  });

  final List<Widget> children;
  final String? header;
  final String? footer;
  final EdgeInsetsGeometry margin;
  final double? dividerIndent;
  final Clip clipBehavior;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      final item = children[i];
      rows.add(item);
      if (i < children.length - 1) {
        final hasLeading = item is GrassBagListTile && item.leading != null;
        final indent = dividerIndent ?? (hasLeading ? 60.0 : 16.0);
        rows.add(
          Divider(
            height: 0.5,
            thickness: 0.5,
            indent: indent,
            endIndent: 16,
            color: t.sep,
          ),
        );
      }
    }

    final innerColumn = Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: rows,
      ),
    );
    final platter = InheritedGlassSurfaceStyle(
      surfaceStyle: GlassSurfaceStyle.solid,
      child: _GrassBagSectionTileRadiusScope(
        radius: GrassBagMotion.concentricRadius(24.0, 6.0),
        child: GrassBagFresnelGlassSurface(
          borderRadius: 24,
          elevated: true,
          clipBehavior: clipBehavior,
          child: innerColumn,
        ),
      ),
    );

    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (header != null)
          Padding(
            padding: const EdgeInsets.only(left: 12, right: 12, bottom: 8),
            child: Text(
              header!,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.12,
                color: t.text3,
              ),
            ),
          ),
        platter,
        if (footer != null)
          Padding(
            padding: const EdgeInsets.only(left: 12, right: 12, top: 7),
            child: Text(
              footer!,
              style: TextStyle(fontSize: 11.5, height: 1.42, color: t.text3),
            ),
          ),
      ],
    );

      return margin == EdgeInsets.zero ? content : Padding(padding: margin, child: content);
  }
}

/// Canonical Apple iOS 26 inset-grouped section header (`12.5pt w600`, `left: 12, bottom: 8`, `t.text3`)
/// shared across Settings, Workbench, Model Config, and Feature pages.
class GrassBagSectionHeader extends StatelessWidget {
  const GrassBagSectionHeader(
    this.title, {
    super.key,
    this.padding = const EdgeInsets.only(left: 12, right: 12, bottom: 8),
    this.trailing,
  });

  final String title;
  final EdgeInsetsGeometry padding;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final label = Text(
      title,
      style: TextStyle(
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
        letterSpacing: 0.12,
        color: t.text3,
      ),
    );
    return Padding(
      padding: padding,
      child: trailing == null
          ? label
          : Row(
              children: [
                Expanded(child: label),
                trailing!,
              ],
            ),
    );
  }
}

/// Canonical empty-state card with Apple iOS 26 squircle badge, balanced typography, and optional pill CTA.
class GrassBagEmptyStateCard extends StatelessWidget {
  const GrassBagEmptyStateCard({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.actionLabel,
    this.actionIcon,
    this.onAction,
    this.primaryAction = false,
    this.secondaryActionLabel,
    this.secondaryActionIcon,
    this.onSecondaryAction,
    required this.tier,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final String? actionLabel;
  final IconData? actionIcon;
  final VoidCallback? onAction;
  final bool primaryAction;
  final String? secondaryActionLabel;
  final IconData? secondaryActionIcon;
  final VoidCallback? onSecondaryAction;
  final GrassBagGlassTier tier;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final hasMain = actionLabel != null && onAction != null;
    final hasSecondary = secondaryActionLabel != null && onSecondaryAction != null;
    return GrassBagCard(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          GrassBagSquircleIcon(
            icon: icon,
            color: t.primary,
            size: 42,
            iconSize: 20,
          ),
          const SizedBox(height: 12),
          Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.2,
              color: t.text,
            ),
          ),
          if (subtitle != null && subtitle!.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              subtitle!,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.5, height: 1.45, color: t.text3),
            ),
          ],
          if (hasMain || hasSecondary) ...[
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                if (hasMain)
                  primaryAction
                      ? GrassBagPrimaryGlassButton(
                          label: actionLabel!,
                          icon: actionIcon,
                          height: 36,
                          tier: tier,
                          insideGlass: true,
                          onTap: onAction!,
                        )
                      : GrassBagSecondaryGlassButton(
                          label: actionLabel!,
                          icon: actionIcon,
                          height: 36,
                          tier: tier,
                          insideGlass: true,
                          accentForeground: true,
                          onTap: onAction!,
                        ),
                if (hasSecondary)
                  GrassBagSecondaryGlassButton(
                    label: secondaryActionLabel!,
                    icon: secondaryActionIcon,
                    height: 36,
                    tier: tier,
                    insideGlass: true,
                    onTap: onSecondaryAction!,
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Refined Apple iOS 26 / macOS Tahoe grouped row with soft inset rounded highlight,
/// subtle tactile press feedback, optional macOS-style pill `selected` state, and
/// ZERO sharp Material rectangular highlights!
class _GrassBagSectionTileRadiusScope extends InheritedWidget {
  const _GrassBagSectionTileRadiusScope({
    required this.radius,
    required super.child,
  });

  final double radius;

  static double? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_GrassBagSectionTileRadiusScope>()?.radius;

  @override
  bool updateShouldNotify(covariant _GrassBagSectionTileRadiusScope oldWidget) =>
      oldWidget.radius != radius;
}

class GrassBagListTile extends StatefulWidget {
  const GrassBagListTile({
    super.key,
    this.leading,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
    this.showChevron = false,
    this.selected = false,
    this.borderRadius,
    this.contentPadding = const EdgeInsets.symmetric(horizontal: 15, vertical: 12),
  });

  final Widget? leading;
  final Widget title;
  final Widget? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool showChevron;
  final bool selected;
  final double? borderRadius;
  final EdgeInsetsGeometry contentPadding;

  @override
  State<GrassBagListTile> createState() => _GrassBagListTileState();
}

class _GrassBagListTileState extends State<GrassBagListTile> {
  final ValueNotifier<bool> _pressedNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<bool> _hoveredNotifier = ValueNotifier<bool>(false);
  late final Listenable _interactionListenable;
  ValueNotifier<bool>? _ancestorLongPressNotifier;
  Timer? _pressDelayTimer;
  Timer? _quickFlashTimer;
  bool _didShowPress = false;

  void _onAncestorLongPressChanged() {
    if (!mounted) return;
    final active = _ancestorLongPressNotifier?.value == true;
    _pressDelayTimer?.cancel();
    _pressDelayTimer = null;
    if (_pressedNotifier.value != active) {
      _pressedNotifier.value = active;
    }
  }

  @override
  void initState() {
    super.initState();
    _interactionListenable = Listenable.merge([_pressedNotifier, _hoveredNotifier]);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = _GrassBagLongPressChargeScope.maybeOf(context);
    if (!identical(next, _ancestorLongPressNotifier)) {
      _ancestorLongPressNotifier?.removeListener(_onAncestorLongPressChanged);
      _ancestorLongPressNotifier = next;
      _ancestorLongPressNotifier?.addListener(_onAncestorLongPressChanged);
    }
  }

  @override
  void didUpdateWidget(covariant GrassBagListTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.onTap != null && widget.onTap == null) {
      _pressDelayTimer?.cancel();
      _pressDelayTimer = null;
      _quickFlashTimer?.cancel();
      _quickFlashTimer = null;
      _didShowPress = false;
      _pressedNotifier.value = false;
      _hoveredNotifier.value = false;
    }
  }

  void _setPressed(bool v) {
    _pressDelayTimer?.cancel();
    _pressDelayTimer = null;
    if (v) {
      _quickFlashTimer?.cancel();
      _quickFlashTimer = null;
      _didShowPress = true;
    }
    if (_pressedNotifier.value != v && mounted) {
      _pressedNotifier.value = v;
    }
  }

  void _handleTapDown() {
    _pressDelayTimer?.cancel();
    _quickFlashTimer?.cancel();
    _didShowPress = false;
    final scrollable = Scrollable.maybeOf(context);
    if (scrollable != null) {
      if (scrollable.position.isScrollingNotifier.value) return;
      _pressDelayTimer = Timer(const Duration(milliseconds: 95), () {
        if (!mounted) return;
        if (Scrollable.maybeOf(context)?.position.isScrollingNotifier.value == true) return;
        _didShowPress = true;
        _pressedNotifier.value = true;
      });
    } else {
      _setPressed(true);
    }
  }

  void _triggerQuickFlashIfNeeded() {
    if (_didShowPress) return;
    _pressDelayTimer?.cancel();
    _quickFlashTimer?.cancel();
    _pressedNotifier.value = true;
    _quickFlashTimer = Timer(const Duration(milliseconds: 95), () {
      if (mounted) _pressedNotifier.value = false;
    });
  }

  @override
  void dispose() {
    _ancestorLongPressNotifier?.removeListener(_onAncestorLongPressChanged);
    _pressDelayTimer?.cancel();
    _quickFlashTimer?.cancel();
    _pressedNotifier.dispose();
    _hoveredNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final chevronIcon = Icon(
      CupertinoIcons.chevron_right,
      size: 13.5,
      color: t.text3.withValues(alpha: 0.75),
    );
    final Widget? resolvedTrailing;
    if (widget.trailing != null && widget.showChevron) {
      resolvedTrailing = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          widget.trailing!,
          const SizedBox(width: 6),
          chevronIcon,
        ],
      );
    } else if (widget.trailing != null) {
      resolvedTrailing = widget.trailing;
    } else if (widget.showChevron) {
      resolvedTrailing = chevronIcon;
    } else {
      resolvedTrailing = null;
    }

    // Automatically wire full-row tap to toggle trailing GrassBagGlassSwitch when no custom onTap is set!
    final switchTrailing = widget.trailing is GrassBagGlassSwitch
        ? widget.trailing! as GrassBagGlassSwitch
        : null;
    final VoidCallback? effectiveOnTap = widget.onTap ??
        (switchTrailing != null && switchTrailing.onChanged != null
            ? () => switchTrailing.onChanged!(!switchTrailing.value)
            : null);

    // Keep margin (6, 3) and 0.7px border footprint CONSTANT across selected/unselected
    // states so toggling selection NEVER shifts vertical height (+1.4px) or text X (+3.4px),
    // while honoring explicit `EdgeInsets.zero` callers flush without phantom inset!
    final basePad = widget.contentPadding.resolve(Directionality.of(context));
    final isFlush = basePad == EdgeInsets.zero;
    final innerPad = isFlush
        ? EdgeInsets.zero
        : EdgeInsets.fromLTRB(
            math.max(0.0, basePad.left - 6.7),
            math.max(0.0, basePad.top - 3.7),
            math.max(0.0, basePad.right - 6.7),
            math.max(0.0, basePad.bottom - 3.7),
          );

    final rowInner = Row(
      children: [
        if (widget.leading != null) ...[
          widget.leading!,
          const SizedBox(width: 12),
        ],
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              DefaultTextStyle.merge(
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: widget.selected ? FontWeight.w600 : FontWeight.w500,
                  letterSpacing: -0.15,
                  color: widget.selected ? t.primary : t.text,
                ),
                child: widget.title,
              ),
              if (widget.subtitle != null)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: DefaultTextStyle.merge(
                    style: TextStyle(fontSize: 12, height: 1.32, color: t.text3),
                    child: widget.subtitle!,
                  ),
                ),
            ],
          ),
        ),
        if (resolvedTrailing != null) ...[
          const SizedBox(width: 10),
          resolvedTrailing,
        ],
      ],
    );

    final pressedBg = t.isDark ? Colors.white.withValues(alpha: 0.08) : t.fill1;
    final hoveredBg = t.isDark
        ? Colors.white.withValues(alpha: 0.045)
        : t.fill1.withValues(alpha: t.fill1.a * 0.55);
    final inSection = _GrassBagSectionTileRadiusScope.maybeOf(context) != null;
    final selectedBorder = t.primary.withValues(
      alpha: inSection
          ? (t.isDark ? 0.22 : 0.14)
          : (t.isDark ? 0.34 : 0.22),
    );
    final margin =
        isFlush ? EdgeInsets.zero : const EdgeInsets.symmetric(horizontal: 6, vertical: 3);
    final resolvedRadius =
        widget.borderRadius ?? _GrassBagSectionTileRadiusScope.maybeOf(context) ?? 18.0;

    final selectedGrad = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [
        t.primary.withValues(alpha: t.isDark ? 0.24 : 0.14),
        t.primary.withValues(alpha: t.isDark ? 0.14 : 0.08),
      ],
    );
    final selectedPressedGrad = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [
        t.primary.withValues(alpha: t.isDark ? 0.32 : 0.20),
        t.primary.withValues(alpha: t.isDark ? 0.20 : 0.12),
      ],
    );
    final rowShape = RoundedSuperellipseBorder(
      borderRadius: BorderRadius.circular(resolvedRadius),
      side: BorderSide(
        color: widget.selected ? selectedBorder : selectedBorder.withValues(alpha: 0.0),
        width: 0.7,
      ),
    );

    if (effectiveOnTap == null) {
      return ConstrainedBox(
        constraints: BoxConstraints(minHeight: isFlush ? 0.0 : 44.0),
        child: Container(
          margin: margin,
          padding: innerPad,
          alignment: Alignment.centerLeft,
          decoration: ShapeDecoration(
            color: widget.selected ? null : pressedBg.withValues(alpha: 0.0),
            gradient: widget.selected ? selectedGrad : null,
            shape: rowShape,
          ),
          child: rowInner,
        ),
      );
    }

    // Isolate press/hover highlight into ListenableBuilder so tapping a row NEVER rebuilds
    // title/subtitle/trailing GrassBagGlassSwitch children!
    final restingZeroBg = pressedBg.withValues(alpha: 0.0);
    final interactiveRow = ListenableBuilder(
      listenable: _interactionListenable,
      child: rowInner,
      builder: (context, child) {
        final pressed = _pressedNotifier.value;
        final hovered = _hoveredNotifier.value;
        final bgColor = pressed ? pressedBg : (hovered ? hoveredBg : restingZeroBg);
        // Always provide a 2-stop LinearGradient (never switching between `color` and
        // `gradient`) so `AnimatedContainer` -> `ShapeDecoration.lerp` never violates
        // `!(color != null && gradient != null)` during selection transitions!
        final rowGrad = widget.selected
            ? (pressed ? selectedPressedGrad : selectedGrad)
            : LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [bgColor, bgColor],
              );
        return ConstrainedBox(
          constraints: BoxConstraints(minHeight: isFlush ? 0.0 : 44.0),
          child: AnimatedContainer(
            duration: GrassBagMotion.duration(context, const Duration(milliseconds: 110)),
            curve: Curves.easeOutCubic,
            margin: margin,
            padding: innerPad,
            alignment: Alignment.centerLeft,
            decoration: ShapeDecoration(
              gradient: rowGrad,
              shape: rowShape,
            ),
            child: child,
          ),
        );
      },
    );

    return Semantics(
      button: true,
      selected: widget.selected,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) {
          if (!_hoveredNotifier.value) _hoveredNotifier.value = true;
        },
        onExit: (_) {
          if (_hoveredNotifier.value) _hoveredNotifier.value = false;
        },
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => _handleTapDown(),
          onTapUp: (_) => _setPressed(false),
          onTapCancel: () => _setPressed(false),
          onTap: () {
            _triggerQuickFlashIfNeeded();
            HapticFeedback.selectionClick();
            effectiveOnTap();
          },
          child: interactiveRow,
        ),
      ),
    );
  }
}

/// Snappy 120fps Cupertino-style page route (`260ms` forward / `220ms` reverse) replacing
/// the sluggish `500ms` full-screen clipped `GlassPageRoute` so navigating between Chat,
/// Settings, Terminal, and Detail pages feels instantaneous and stutter-free on Android!
class GrassBagPageRoute<T> extends CupertinoPageRoute<T> {
  GrassBagPageRoute({
    required super.builder,
    super.title,
    super.settings,
    super.maintainState = true,
    super.fullscreenDialog = false,
  });

  @override
  Duration get transitionDuration => defaultTargetPlatform == TargetPlatform.macOS
      ? const Duration(milliseconds: 165)
      : const Duration(milliseconds: 260);

  @override
  Duration get reverseTransitionDuration => defaultTargetPlatform == TargetPlatform.macOS
      ? const Duration(milliseconds: 140)
      : const Duration(milliseconds: 220);

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final bounded = RepaintBoundary(child: child);
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    if (defaultTargetPlatform == TargetPlatform.macOS) {
      if (reduceMotion) {
        return FadeTransition(opacity: animation, child: bounded);
      }
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      return FadeTransition(
        opacity: curved,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.988, end: 1.0).animate(curved),
          child: bounded,
        ),
      );
    }
    if (reduceMotion) {
      // Preserve `_CupertinoBackGestureDetector` so iOS interactive edge swipe-back
      // stays 100% functional even when Reduce Motion replaces slide pushes with cross-fade!
      if (navigator?.userGestureInProgress == true) {
        return super.buildTransitions(
          context,
          animation,
          secondaryAnimation,
          bounded,
        );
      }
      return super.buildTransitions(
        context,
        kAlwaysCompleteAnimation,
        kAlwaysDismissedAnimation,
        FadeTransition(opacity: animation, child: bounded),
      );
    }
    return super.buildTransitions(
      context,
      animation,
      secondaryAnimation,
      bounded,
    );
  }
}

/// Kyant0 `AndroidLiquidGlass`-inspired tactile spring wrapper combining:
/// - Underdamped spring swell/press response (`GlassSpring.bouncy`)
/// - Magnetic `tanh` rubber-band finger follow & subtle anisotropic stretch while pressed
/// - Pointer-following radial specular highlight (`InteractiveHighlight`)
/// - Non-competing `Listener` tracking so `ListView` vertical scrolling stays 100% silky!
class GrassBagSpringTap extends StatefulWidget {
  const GrassBagSpringTap({
    super.key,
    required this.child,
    required this.onTap,
    this.onLongPress,
    this.pressedScale = 0.962,
    this.flexLift = false,
    this.haptic = false,
    this.enablePointerGlow = false,
    this.enabled = true,
    this.borderRadius,
    this.isCircle = false,
    this.minHitWidth,
    this.minHitHeight,
  });

  final Widget child;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final double pressedScale;
  /// When true, applies authentic `UiUi/FlexInteraction` buoyant lift (`> 1.0`),
  /// volume-preserving anisotropic drag deformation, and finger-following spotlight glow!
  final bool flexLift;
  final bool haptic;
  final bool enablePointerGlow;
  final bool enabled;
  final double? borderRadius;
  final bool isCircle;
  final double? minHitWidth;
  final double? minHitHeight;

  @override
  State<GrassBagSpringTap> createState() => _GrassBagSpringTapState();
}

class _GrassBagLongPressChargeScope extends InheritedNotifier<ValueNotifier<bool>> {
  const _GrassBagLongPressChargeScope({
    required ValueNotifier<bool> super.notifier,
    required super.child,
  });

  static ValueNotifier<bool>? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<_GrassBagLongPressChargeScope>()
        ?.notifier;
  }
}

bool isGrassBagLongPressActive(BuildContext context) =>
    _GrassBagLongPressChargeScope.maybeOf(context)?.value == true;

class _SpringTickProxy extends ChangeNotifier {
  void notify() => notifyListeners();
}

class _GrassBagSpringTapState extends State<GrassBagSpringTap>
    with TickerProviderStateMixin {
  final _SpringTickProxy _tickProxy = _SpringTickProxy();
  final ValueNotifier<Offset> _pointerPosNotifier = ValueNotifier<Offset>(Offset.zero);
  final ValueNotifier<bool> _hoveredNotifier = ValueNotifier<bool>(false);
  late final Listenable _glowRepaintListenable =
      Listenable.merge([_tickProxy, _pointerPosNotifier, _hoveredNotifier]);
  late final Listenable _visualListenable =
      Listenable.merge([_tickProxy, _hoveredNotifier]);
  SingleSpringController? _pressSpring;
  SingleSpringController? _dragXSpring;
  SingleSpringController? _dragYSpring;
  UiUiFlexAnimator? _flex;
  Ticker? _flexTicker;
  Duration? _flexLastElapsed;
  ValueNotifier<bool>? _ancestorLongPressNotifier;
  Timer? _scrollDeferTimer;
  int? _activePointerId;
  Offset _startPos = Offset.zero;
  bool _tracking = false;
  bool _engaged = false;
  bool _didEngageThisGesture = false;
  bool _inScrollable = false;

  Size _measuredFlexSize() {
    final rb = mounted ? context.findRenderObject() : null;
    if (rb is RenderBox && rb.hasSize && rb.size.width > 0 && rb.size.height > 0) {
      return rb.size;
    }
    return const Size(44.0, 44.0);
  }

  void _ensureFlexTicker() {
    if (!mounted) return;
    _flex ??= UiUiFlexAnimator();
    _flexTicker ??= createTicker(_onFlexTick);
    if (!_flexTicker!.isActive) {
      _flexLastElapsed = null;
      _flexTicker!.start();
    }
  }

  void _stopFlexTicker() {
    if (_flexTicker != null && _flexTicker!.isActive) {
      _flexTicker!.stop();
    }
    _flexLastElapsed = null;
  }

  void _onFlexTick(Duration elapsed) {
    final flex = _flex;
    if (flex == null) {
      _stopFlexTicker();
      return;
    }
    final dt = _flexLastElapsed == null
        ? (1.0 / 60.0)
        : ((elapsed - _flexLastElapsed!).inMicroseconds / 1000000.0).clamp(0.001, 0.033);
    _flexLastElapsed = elapsed;
    final settled = flex.advance(dt);
    _pointerPosNotifier.value = flex.glowPosition;
    if (settled) {
      _stopFlexTicker();
    }
    _tickProxy.notify();
  }

  void _onAncestorLongPressChanged() {
    if (_ancestorLongPressNotifier?.value == true) {
      _release(force: true);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextNotifier = _GrassBagLongPressChargeScope.maybeOf(context);
    if (!identical(nextNotifier, _ancestorLongPressNotifier)) {
      _ancestorLongPressNotifier?.removeListener(_onAncestorLongPressChanged);
      _ancestorLongPressNotifier = nextNotifier;
      _ancestorLongPressNotifier?.addListener(_onAncestorLongPressChanged);
      if (nextNotifier?.value == true) {
        _release(force: true);
      }
    }
  }

  /// Lazily allocates spring controllers & tickers ONLY on first genuine press!
  /// Tree depth stays 100% constant at rest, during press, and when disabled, so stateful
  /// children NEVER unmount/remount mid-tap.
  void _ensurePressSpring() {
    if (_pressSpring != null) return;
    _pressSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.interactive(duration: const Duration(milliseconds: 200)),
      initialValue: 0.0,
    )..addListener(_tickProxy.notify);
  }

  void _ensureDragSprings() {
    if (_dragXSpring != null) return;
    _dragXSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.smooth(duration: const Duration(milliseconds: 190)),
      initialValue: 0.0,
    )..addListener(_tickProxy.notify);
    _dragYSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.smooth(duration: const Duration(milliseconds: 190)),
      initialValue: 0.0,
    )..addListener(_tickProxy.notify);
  }

  @override
  void didUpdateWidget(covariant GrassBagSpringTap oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled && !widget.enabled) {
      _release(force: true);
    }
  }

  @override
  void dispose() {
    _ancestorLongPressNotifier?.removeListener(_onAncestorLongPressChanged);
    _scrollDeferTimer?.cancel();
    _flexTicker?.dispose();
    _pressSpring?.removeListener(_tickProxy.notify);
    _dragXSpring?.removeListener(_tickProxy.notify);
    _dragYSpring?.removeListener(_tickProxy.notify);
    _pressSpring?.dispose();
    _dragXSpring?.dispose();
    _dragYSpring?.dispose();
    _pointerPosNotifier.dispose();
    _hoveredNotifier.dispose();
    _tickProxy.dispose();
    super.dispose();
  }

  static double _tanh(double x) {
    final e2x = math.exp(2.0 * x.clamp(-6.0, 6.0));
    return (e2x - 1.0) / (e2x + 1.0);
  }

  void _engagePress() {
    if (!_tracking || _engaged || !mounted) return;
    if (GrassBagMotion.reduceMotion(context)) return;
    _engaged = true;
    _didEngageThisGesture = true;
    if (widget.flexLift) {
      _flex ??= UiUiFlexAnimator();
      _flex!.engage(
        size: _measuredFlexSize(),
        localTouch: _startPos,
        liftEnabled: true,
        flexEnabled: !_inScrollable,
        reduceMotion: false,
      );
      _ensureFlexTicker();
      return;
    }
    _ensurePressSpring();
    _pressSpring!.spring = GlassSpring.smooth(duration: const Duration(milliseconds: 95));
    _pressSpring!.animateTo(1.0);
  }

  /// Ensures brisk 35–85ms taps inside a `Scrollable` still deliver a crisp tactile response
  /// without post-release underdamped oscillation!
  void _triggerQuickTapImpulse() {
    if (!mounted || GrassBagMotion.reduceMotion(context)) return;
    if (widget.flexLift) {
      _flex ??= UiUiFlexAnimator();
      _flex!.quickPulse(
        size: _measuredFlexSize(),
        localTouch: _startPos,
        reduceMotion: false,
      );
      _ensureFlexTicker();
      return;
    }
    _ensurePressSpring();
    _pressSpring!.spring = GlassSpring.smooth(
      duration: const Duration(milliseconds: 185),
    );
    _pressSpring!.animateTo(0.0, fromVelocity: 8.5);
  }

  void _release({bool force = false}) {
    _scrollDeferTimer?.cancel();
    _scrollDeferTimer = null;
    if (!_tracking && !force) return;
    _activePointerId = null;
    _tracking = false;
    final wasEngaged = _engaged;
    _engaged = false;
    final reduceMotion = mounted && GrassBagMotion.reduceMotion(context);
    if (widget.flexLift && _flex != null) {
      if (reduceMotion) {
        _flex!.snapToRest();
        _stopFlexTicker();
        _tickProxy.notify();
      } else if (wasEngaged || !_flex!.isAtRest) {
        _flex!.release(
          size: _measuredFlexSize(),
          reduceMotion: false,
        );
        _ensureFlexTicker();
      }
      return;
    }
    final press = _pressSpring;
    if (press != null && (wasEngaged || press.value.abs() > 0.001 || press.velocity.abs() > 0.001)) {
      if (reduceMotion) {
        press.setValue(0.0);
      } else {
        press.spring = GlassSpring.smooth(
          duration: const Duration(milliseconds: 185),
        );
        press.animateTo(0.0);
      }
    }
    final dx = _dragXSpring;
    if (dx != null && (dx.value.abs() > 0.001 || dx.velocity.abs() > 0.001)) {
      if (reduceMotion) {
        dx.setValue(0.0);
      } else {
        dx.animateTo(0.0);
      }
    }
    final dy = _dragYSpring;
    if (dy != null && (dy.value.abs() > 0.001 || dy.velocity.abs() > 0.001)) {
      if (reduceMotion) {
        dy.setValue(0.0);
      } else {
        dy.animateTo(0.0);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    // Omit unconditional per-button RepaintBoundary (saves 10-25+ offscreen GPU textures
    // per chat turn inside SliverList.builder, which already isolates each turn boundary!).
    final inner = ListenableBuilder(
      listenable: _visualListenable,
      child: widget.child,
      builder: (context, child) {
        final hovered = _hoveredNotifier.value && widget.enabled;
        final hasExplicitShape = widget.isCircle || widget.borderRadius != null;

        final double p;
        final double dx;
        final double dy;
        final double uniformScale;
        final bool atRest;
        final Matrix4 mat;

        if (widget.flexLift && _flex != null) {
          final flex = _flex!;
          atRest = flex.isAtRest;
          p = flex.glowOpacity;
          dx = flex.translationX;
          dy = flex.translationY;
          if (atRest) {
            uniformScale = 1.0;
            mat = Matrix4.identity();
          } else {
            final sx = flex.scaleX.clamp(0.92, 1.12);
            final sy = flex.scaleY.clamp(0.92, 1.12);
            uniformScale = (sx + sy) * 0.5;
            mat = Matrix4.identity()
              ..translateByDouble(dx, dy, 0.0, 1.0)
              ..scaleByDouble(sx, sy, 1.0, 1.0);
          }
        } else {
          p = _pressSpring?.value ?? 0.0;
          dx = _dragXSpring?.value ?? 0.0;
          dy = _dragYSpring?.value ?? 0.0;
          atRest = p.abs() < 0.0005 && dx.abs() < 0.01 && dy.abs() < 0.01;
          if (atRest) {
            uniformScale = 1.0;
            mat = Matrix4.identity();
          } else {
            uniformScale = (1.0 + (widget.pressedScale - 1.0) * p).clamp(0.84, 1.08);
            mat = Matrix4.identity()
              ..translateByDouble(dx, dy, 0.0, 1.0)
              ..scaleByDouble(uniformScale, uniformScale, 1.0, 1.0);
          }
        }

        final showSpecular = ((widget.enablePointerGlow || widget.flexLift) && p > 0.01) ||
            (hasExplicitShape && (hovered || p > 0.01));

        return LiquidGlassSelfScaleScope(
          selfScaled: LiquidGlassSelfScaleScope.of(context) ||
              (!atRest && uniformScale < LiquidGlassSelfScaleScope.freezeScaleThreshold),
          child: Transform(
            alignment: Alignment.center,
            transform: mat,
            child: CustomPaint(
              foregroundPainter: showSpecular
                  ? _KyantPointerGlowPainter(
                      repaint: _glowRepaintListenable,
                      centerNotifier: _pointerPosNotifier,
                      progress: (widget.enablePointerGlow || widget.flexLift)
                          ? p.clamp(0.0, 1.0)
                          : 0.0,
                      hoverStrength: hovered ? 1.0 : 0.0,
                      pressVeil: hasExplicitShape ? p.clamp(0.0, 1.0) : 0.0,
                      isDark: t.isDark,
                      accent: t.primaryHi,
                      borderRadius: widget.borderRadius,
                      isCircle: widget.isCircle,
                      scale: uniformScale,
                      translateX: dx,
                      translateY: dy,
                      minHitWidth: widget.minHitWidth,
                      minHitHeight: widget.minHitHeight,
                    )
                  : null,
              child: child!,
            ),
          ),
        );
      },
    );

    return MouseRegion(
      cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: widget.enabled
          ? (_) {
              if (!_hoveredNotifier.value) _hoveredNotifier.value = true;
            }
          : null,
      onExit: (_) {
        if (_hoveredNotifier.value) _hoveredNotifier.value = false;
      },
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: widget.enabled
            ? (e) {
                // Never press-bounce buttons on right-click or middle-click on desktop/trackpad!
                if (e.kind == PointerDeviceKind.mouse &&
                    (e.buttons & kPrimaryMouseButton) == 0) {
                  return;
                }
                // Ignore secondary multi-touch pointers so they never clobber the active press!
                if (_activePointerId != null) return;
                _scrollDeferTimer?.cancel();
                _activePointerId = e.pointer;
                _tracking = true;
                _engaged = false;
                _didEngageThisGesture = false;
                _startPos = e.localPosition;
                _pointerPosNotifier.value = e.localPosition;
                final scrollable = Scrollable.maybeOf(context);
                _inScrollable = scrollable != null;
                if (scrollable?.position.isScrollingNotifier.value == true) {
                  _tracking = false;
                  _activePointerId = null;
                  return;
                }
                if (_inScrollable) {
                  // Defer press-scale inside scrollables until kPressTimeout (~95ms) so normal
                  // ListView/GridView drags cancel cleanly before shrinking or bouncing cards!
                  _scrollDeferTimer = Timer(const Duration(milliseconds: 95), () {
                    if (!mounted) return;
                    if (Scrollable.maybeOf(context)?.position.isScrollingNotifier.value == true) {
                      _release();
                      return;
                    }
                    _engagePress();
                  });
                } else {
                  _engagePress();
                }
              }
            : null,
        onPointerMove: widget.enabled
            ? (e) {
                if (!_tracking || _activePointerId != e.pointer) return;
                final delta = e.localPosition - _startPos;
                final slop = _inScrollable ? 10.0 : 22.0;
                if (delta.distance > slop) {
                  _release();
                  return;
                }
                _pointerPosNotifier.value = e.localPosition;
                // Magnetic finger-follow only on floating chrome outside scrollables
                if (_engaged && !_inScrollable) {
                  if (widget.flexLift && _flex != null) {
                    final size = _measuredFlexSize();
                    final clipped = Offset(
                      e.localPosition.dx.clamp(0.0, size.width),
                      e.localPosition.dy.clamp(0.0, size.height),
                    );
                    _flex!.track(
                      size: size,
                      localTouch: clipped,
                      translation: Offset(
                        delta.dx.clamp(-60.0, 60.0),
                        delta.dy.clamp(-60.0, 60.0),
                      ),
                      internalTranslation: clipped - _startPos,
                      liftEnabled: true,
                      flexEnabled: true,
                      reduceMotion: false,
                    );
                    _ensureFlexTicker();
                  } else {
                    _ensureDragSprings();
                    const maxPull = 3.5;
                    _dragXSpring!.setValue(maxPull * _tanh(delta.dx * 0.08));
                    _dragYSpring!.setValue(maxPull * _tanh(delta.dy * 0.08));
                  }
                }
              }
            : null,
        onPointerUp: widget.enabled
            ? (e) {
                if (_activePointerId == e.pointer) _release();
              }
            : null,
        onPointerCancel: widget.enabled
            ? (e) {
                if (_activePointerId == e.pointer) _release();
              }
            : null,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onLongPress: (!widget.enabled || widget.onLongPress == null)
              ? null
              : () {
                  _release(force: true);
                  HapticFeedback.mediumImpact();
                  widget.onLongPress!();
                },
          onTap: widget.enabled
              ? () {
                  if (!_didEngageThisGesture) {
                    _triggerQuickTapImpulse();
                  }
                  if (widget.haptic) HapticFeedback.selectionClick();
                  widget.onTap();
                }
              : null,
          child: (widget.minHitWidth != null || widget.minHitHeight != null)
              ? GrassBagHitTarget(
                  minWidth: widget.minHitWidth ?? 0.0,
                  minHeight: widget.minHitHeight ?? 0.0,
                  child: inner,
                )
              : inner,
        ),
      ),
    );
  }
}

class _KyantPointerGlowPainter extends CustomPainter {
  const _KyantPointerGlowPainter({
    required super.repaint,
    required this.centerNotifier,
    required this.progress,
    this.hoverStrength = 0.0,
    this.pressVeil = 0.0,
    required this.isDark,
    required this.accent,
    this.borderRadius,
    this.isCircle = false,
    this.scale = 1.0,
    this.translateX = 0.0,
    this.translateY = 0.0,
    this.minHitWidth,
    this.minHitHeight,
  });

  final ValueNotifier<Offset> centerNotifier;
  final double progress;
  final double hoverStrength;
  final double pressVeil;
  final bool isDark;
  final Color accent;
  final double? borderRadius;
  final bool isCircle;
  final double scale;
  final double translateX;
  final double translateY;
  final double? minHitWidth;
  final double? minHitHeight;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    if (progress <= 0.005 && hoverStrength <= 0.005 && pressVeil <= 0.005) return;
    final rect = Offset.zero & size;
    final hasExplicitShape = isCircle || borderRadius != null;
    final isCapsule = !isCircle && borderRadius != null && borderRadius! >= 900;
    final clipR = isCapsule
        ? size.shortestSide * 0.5
        : (borderRadius ?? math.min(size.shortestSide * 0.5, 18.0))
            .clamp(0.0, size.shortestSide * 0.5);

    void clipToShape() {
      if (isCircle) {
        canvas.clipPath(Path()..addOval(rect));
      } else if (isCapsule) {
        canvas.clipRRect(RRect.fromRectAndRadius(rect, Radius.circular(clipR)));
      } else {
        canvas.clipRSuperellipse(RSuperellipse.fromRectAndRadius(rect, Radius.circular(clipR)));
      }
    }

    void strokeInsetShape(Paint rimPaint) {
      final inset = rect.deflate(0.35);
      if (isCircle) {
        canvas.drawOval(inset, rimPaint);
      } else if (isCapsule) {
        canvas.drawRRect(
          RRect.fromRectAndRadius(inset, Radius.circular(math.max(0.0, inset.shortestSide * 0.5))),
          rimPaint,
        );
      } else {
        canvas.drawRSuperellipse(
          RSuperellipse.fromRectAndRadius(
            inset,
            Radius.circular((clipR - 0.35).clamp(0.0, inset.shortestSide * 0.5)),
          ),
          rimPaint,
        );
      }
    }

    // 1. Crisp, uniform Apple-native hover/press surface veil & hairline specular rim
    //    (strictly clipped to explicit shapes so zero blotches or rectangular seams ever appear).
    if (hasExplicitShape && (hoverStrength > 0.005 || pressVeil > 0.005)) {
      final veilAlpha = isDark
          ? (hoverStrength * 0.045 + pressVeil * 0.065).clamp(0.0, 0.11)
          : (hoverStrength * 0.032 + pressVeil * 0.055).clamp(0.0, 0.09);
      final veilColor = isDark ? Colors.white : Colors.black;
      canvas.save();
      clipToShape();
      canvas.drawRect(rect, Paint()..color = veilColor.withValues(alpha: veilAlpha));
      canvas.restore();

      if (hoverStrength > 0.005) {
        final rimAlpha = isDark ? 0.11 * hoverStrength : 0.07 * hoverStrength;
        final rimPaint = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.65
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              (isDark ? Colors.white : Colors.black).withValues(alpha: rimAlpha),
              (isDark ? Colors.white : Colors.black).withValues(alpha: rimAlpha * 0.25),
            ],
          ).createShader(rect);
        strokeInsetShape(rimPaint);
      }
    }

    // 2. Restrained micro-specular pointer sheen when `enablePointerGlow: true` is active.
    if (progress <= 0.005) return;
    final radius = math.max(size.shortestSide * 0.82, 28.0);
    final padX = minHitWidth != null ? math.max(0.0, (minHitWidth! - size.width) * 0.5) : 0.0;
    final padY = minHitHeight != null ? math.max(0.0, (minHitHeight! - size.height) * 0.5) : 0.0;
    final rawLocal = centerNotifier.value - Offset(padX, padY) - Offset(translateX, translateY);
    final boxCenter = rect.center;
    final invS = scale.abs() > 0.05 ? (1.0 / scale) : 1.0;
    final center = boxCenter + (rawLocal - boxCenter) * invS;

    final spotColor = Color.lerp(Colors.white, accent, isDark ? 0.14 : 0.22)!;
    canvas.save();
    clipToShape();
    final paint = Paint()
      ..blendMode = BlendMode.srcOver
      ..shader = RadialGradient(
        colors: [
          spotColor.withValues(alpha: (isDark ? 0.075 : 0.095) * progress),
          spotColor.withValues(alpha: (isDark ? 0.030 : 0.040) * progress),
          spotColor.withValues(alpha: 0.0),
        ],
        stops: const [0.0, 0.42, 1.0],
      ).createShader(Rect.fromCircle(center: center, radius: radius));
    canvas.drawRect(rect, paint);
    canvas.restore();

    if (hasExplicitShape) {
      final rimColor = isDark ? Colors.white : Color.lerp(Colors.white, accent, 0.20)!;
      final rimPaint = Paint()
        ..blendMode = BlendMode.srcOver
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.65
        ..shader = RadialGradient(
          colors: [
            rimColor.withValues(alpha: (isDark ? 0.14 : 0.20) * progress),
            rimColor.withValues(alpha: 0.0),
          ],
        ).createShader(Rect.fromCircle(center: center, radius: radius * 0.88));
      strokeInsetShape(rimPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _KyantPointerGlowPainter old) =>
      old.progress != progress ||
      old.hoverStrength != hoverStrength ||
      old.pressVeil != pressVeil ||
      old.isDark != isDark ||
      old.accent != accent ||
      old.borderRadius != borderRadius ||
      old.isCircle != isCircle ||
      old.scale != scale ||
      old.translateX != translateX ||
      old.translateY != translateY ||
      old.minHitWidth != minHitWidth ||
      old.minHitHeight != minHitHeight;
}

/// Canonical Apple HIG `44×44pt` touch-target icon action button with optional compact
/// `30–36pt` tonal circular or squircle visual orb and zero stray pointer-glow wireframes.
class GrassBagIconActionButton extends StatelessWidget {
  const GrassBagIconActionButton({
    super.key,
    required this.icon,
    required this.onTap,
    this.tooltip,
    this.iconSize = 16.0,
    this.visualSize = 32.0,
    this.hitSize = 44.0,
    this.isCircle = true,
    this.filled = false,
    this.iconColor,
    this.backgroundColor,
    this.enabled = true,
    this.haptic = true,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final String? tooltip;
  final double iconSize;
  final double visualSize;
  final double hitSize;
  final bool isCircle;
  final bool filled;
  final Color? iconColor;
  final Color? backgroundColor;
  final bool enabled;
  final bool haptic;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final active = enabled && onTap != null;
    final fg = iconColor ?? (active ? t.text2 : t.text3.withValues(alpha: 0.45));
    final bg = backgroundColor ??
        (filled
            ? (t.isDark ? Colors.white.withValues(alpha: 0.09) : t.fill1)
            : Colors.transparent);
    final visual = SizedBox(
      width: visualSize,
      height: visualSize,
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: bg,
          shape: isCircle
              ? const CircleBorder()
              : RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(visualSize * 0.30),
                ),
        ),
        child: Center(
          child: Icon(icon, size: iconSize, color: fg),
        ),
      ),
    );
    final btn = Semantics(
      button: true,
      enabled: active,
      label: tooltip,
      child: GrassBagSpringTap(
        enabled: active,
        haptic: haptic,
        pressedScale: 0.90,
        isCircle: isCircle,
        enablePointerGlow: false,
        minHitWidth: hitSize,
        minHitHeight: hitSize,
        onTap: () => onTap?.call(),
        child: visual,
      ),
    );
    if (tooltip == null || tooltip!.isEmpty) return btn;
    return Tooltip(
      message: tooltip!,
      excludeFromSemantics: true,
      child: btn,
    );
  }
}

/// Prominent Apple iOS 27 tinted Liquid Glass capsule CTA button powered by [GlassButton.custom]:
/// - Full 3D GPU optical refraction (`GlassBodyMode.clear`) + [LiquidStretch] + [GlassGlow] on canvas
/// - Clean borderless luminous capsule inside floating glass sheets/dialogs (zero double-glass wireframes!)
class GrassBagPrimaryGlassButton extends StatelessWidget {
  const GrassBagPrimaryGlassButton({
    super.key,
    required this.label,
    required this.onTap,
    required this.tier,
    this.icon,
    this.height = 44,
    this.insideGlass = false,
    this.enabled = true,
    this.color,
    this.foregroundColor,
    this.padding = const EdgeInsets.symmetric(horizontal: 14),
  });

  final String label;
  final VoidCallback? onTap;
  final GrassBagGlassTier tier;
  final IconData? icon;
  final double height;
  final bool insideGlass;
  final bool enabled;
  final Color? color;
  final Color? foregroundColor;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final active = enabled && onTap != null;
    final bg = color ?? t.primary;
    final fg = foregroundColor ?? t.onPrimary;
    final effectiveTier = resolveEffectiveGlassTier(context, tier);
    final isSolid = effectiveTier == GrassBagGlassTier.solid;
    final inRefractiveGlass = _isInsideRefractiveGlass(context);
    final inSolidCard =
        InheritedGlassSurfaceStyle.maybeOf(context) == GlassSurfaceStyle.solid;
    final renderAsSolidCapsule = isSolid || insideGlass || inSolidCard || inRefractiveGlass;
    final useOwn = !renderAsSolidCapsule;

    final compact = height <= 34;
    final hero = height >= 46;
    final clampedScaler = compact
        ? MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.2)
        : null;
    final labelRow = Padding(
      padding: padding,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (icon != null) ...[
            Icon(icon, size: compact ? 14 : (hero ? 18 : 16), color: fg),
            SizedBox(width: compact ? 4.5 : (hero ? 7 : 6)),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textScaler: clampedScaler,
              style: TextStyle(
                fontSize: compact ? 12.2 : (hero ? 15.0 : 13.5),
                fontWeight: FontWeight.w600,
                letterSpacing: hero ? -0.1 : -0.15,
                color: fg,
              ),
            ),
          ),
        ],
      ),
    );

    final isFrosted = effectiveTier == GrassBagGlassTier.frosted;
    final s = resolveAmbientGlassOpticalStrength(context);
    final materialize =
        context.dependOnInheritedWidgetOfExactType<GrassBagMaterializeScope>();
    final buttonMaterializeAnim =
        (materialize?.fadeForeground ?? false) ? materialize?.animation : null;
    final buttonMaterializeVis = buttonMaterializeAnim == null &&
            (materialize?.fadeForeground ?? false)
        ? GrassBagMaterializeScope.progressOf(context)
        : 1.0;

    if (!renderAsSolidCapsule &&
        GrassBagGlassConfig.useWebOpticalLiquidEngine &&
        (effectiveTier == GrassBagGlassTier.liquid ||
            effectiveTier == GrassBagGlassTier.frosted)) {
      var primaryStyle = GrassBagWebGlassStyle.button(
        t,
        effectiveTier,
        tint: bg,
        elevated: true,
        opticalStrength: s,
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
      ).copyWith(
        tintColor: bg.withValues(alpha: t.isDark ? 0.90 : 0.94),
        highlightAlpha: t.isDark ? 0.68 : 0.84,
        shadows: [
          BoxShadow(
            color: bg.withValues(alpha: t.isDark ? 0.34 : 0.28),
            blurRadius: hero ? 18.0 : 14.0,
            offset: Offset(0, hero ? 6.0 : 4.0),
          ),
          BoxShadow(
            color: Colors.black.withValues(alpha: t.isDark ? 0.24 : 0.08),
            blurRadius: 8.0,
            offset: const Offset(0, 2.0),
          ),
        ],
      );
      final maxRefractionH = math.min(primaryStyle.refractionHeight, height * 0.40);
      if (primaryStyle.refractionHeight > maxRefractionH) {
        primaryStyle = primaryStyle.copyWith(refractionHeight: maxRefractionH);
      }
      return Semantics(
        button: true,
        enabled: active,
        label: label,
        child: GrassBagWebInteractiveGlassButton(
          style: primaryStyle,
          isCapsule: true,
          isCircle: false,
          height: height,
          enabled: active,
          visibility: buttonMaterializeVis,
          materializeAnimation: buttonMaterializeAnim,
          haptic: false,
          suppressStretch: isGrassBagLongPressActive(context),
          onTap: active
              ? () {
                  GrassBagHaptics.confirm();
                  onTap!();
                }
              : null,
          child: labelRow,
        ),
      );
    }

    if (!renderAsSolidCapsule &&
        GrassBagGlassConfig.useKyantLiquidEngine &&
        (effectiveTier == GrassBagGlassTier.liquid ||
            effectiveTier == GrassBagGlassTier.frosted)) {
      var primaryStyle = KyantLiquidGlassStyle.button(
        t,
        effectiveTier,
        tint: bg,
        elevated: true,
        opticalStrength: s,
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
      ).copyWith(
        // Keep vivid, high-contrast theme accent on primary CTAs in both Light & Dark modes
        // while preserving Liquid Glass edge speculars and depth shadow.
        tintColor: bg.withValues(alpha: t.isDark ? 0.90 : 0.94),
        highlightAlpha: t.isDark ? 0.68 : 0.84,
        shadows: [
          BoxShadow(
            color: bg.withValues(alpha: t.isDark ? 0.34 : 0.28),
            blurRadius: hero ? 18.0 : 14.0,
            offset: Offset(0, hero ? 6.0 : 4.0),
          ),
          BoxShadow(
            color: Colors.black.withValues(alpha: t.isDark ? 0.24 : 0.08),
            blurRadius: 8.0,
            offset: const Offset(0, 2.0),
          ),
        ],
      );
      final maxRefractionH = math.min(primaryStyle.refractionHeight, height * 0.40);
      if (primaryStyle.refractionHeight > maxRefractionH) {
        primaryStyle = primaryStyle.copyWith(refractionHeight: maxRefractionH);
      }
      return Semantics(
        button: true,
        enabled: active,
        label: label,
        child: KyantInteractiveGlassButton(
          style: primaryStyle,
          isCapsule: true,
          isCircle: false,
          height: height,
          enabled: active,
          visibility: buttonMaterializeVis,
          materializeAnimation: buttonMaterializeAnim,
          haptic: false,
          suppressStretch: isGrassBagLongPressActive(context),
          onTap: active
              ? () {
                  GrassBagHaptics.confirm();
                  onTap!();
                }
              : null,
          child: labelRow,
        ),
      );
    }

    final glassSettings = renderAsSolidCapsule
        ? null
        : LiquidGlassSettings(
            bodyMode: GlassBodyMode.clear,
            glassColor: bg.withValues(alpha: t.isDark ? 0.82 : 0.88),
            blur: isFrosted ? 8.0 : (kIsWeb ? 6.5 : 2.0),
            frost: 0.0,
            frostOpacity: 0.0,
            thickness: isFrosted ? 1.0 : (14.0 + 6.0 * s),
            refractiveIndex: isFrosted ? 1.01 : (1.16 + 0.08 * s),
            lensModel: GlassLensModel.paraxial,
            chromaticAberration: 0.0,
            saturation: isFrosted ? 1.0 : (1.18 + 0.16 * s),
            lightAngle: 0.75 * math.pi,
            lightIntensity: kIsWeb && !isFrosted ? 0.12 : 0.0,
            ambientStrength: 0.0,
            fresnelStrength: kIsWeb && !isFrosted ? 0.28 : 0.0,
            edgeAbsorption: 0.0,
            rimLight: isFrosted ? 0.30 : (0.64 + 0.22 * s),
            rimShade: t.isDark ? 0.0 : 0.14,
            bodyShade: 0.0,
            specularSharpness: GlassSpecularSharpness.medium,
            shadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: t.isDark ? 0.24 : 0.12),
                blurRadius: 8,
                blurStyle: BlurStyle.outer,
                offset: const Offset(0, 2.5),
              ),
            ],
          );

    final inScrollable = Scrollable.maybeOf(context) != null;
    final longPressActive = isGrassBagLongPressActive(context);
    final isDesktopPointer = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux);
    return Semantics(
      button: true,
      enabled: active,
      label: label,
      child: GlassButton.custom(
        onTap: () {
          if (!active) return;
          GrassBagHaptics.confirm();
          onTap!();
        },
        enabled: active,
        height: height,
        shape: const LiquidRoundedRectangle(borderRadius: 999),
        useOwnLayer: useOwn,
        quality: renderAsSolidCapsule ? null : GrassBagGlassConfig.chromeQualityFor(effectiveTier),
        surfaceStyle: renderAsSolidCapsule ? GlassSurfaceStyle.solid : GlassSurfaceStyle.glass,
        style: GlassButtonStyle.filled,
        color: renderAsSolidCapsule ? bg.withValues(alpha: insideGlass && !isSolid ? 0.92 : 1.0) : null,
        settings: glassSettings,
        interactionScale: (isDesktopPointer || inScrollable || longPressActive) ? 1.0 : 1.025,
        stretch: (isDesktopPointer || inScrollable || longPressActive || !useOwn) ? 0.0 : 0.14,
        persistPressOnDrag: !inScrollable,
        anchorStretch: true,
        ambientBaseLight: isDesktopPointer ? 0.09 : null,
        pressLightColor: Colors.white.withValues(alpha: 0.68),
        glowRadius: (isDesktopPointer || inScrollable) ? 0.0 : 0.85,
        glowBlurRadius: 6.0,
        glowOpacity: 0.52,
        glowColor: (isDesktopPointer || inScrollable)
            ? Colors.transparent
            : Colors.white.withValues(alpha: 0.16),
        child: labelRow,
      ),
    );
  }
}

/// Secondary Apple iOS 27 crystal translucent glass capsule button powered by [GlassButton.custom]:
/// - Full 3D GPU optical refraction (`GlassBodyMode.clear`) on canvas
/// - Clean borderless iOS 27 translucent filled capsule (`_UIAlertControllerFilledBackgroundView`)
///   inside floating glass sheets, drawers, and dialogs (ZERO fat white wireframe outlines!)
class GrassBagSecondaryGlassButton extends StatelessWidget {
  const GrassBagSecondaryGlassButton({
    super.key,
    required this.label,
    required this.onTap,
    required this.tier,
    this.icon,
    this.height = 44,
    this.insideGlass = false,
    this.destructive = false,
    this.accentForeground = false,
    this.enabled = true,
    this.padding = const EdgeInsets.symmetric(horizontal: 14),
  });

  final String label;
  final VoidCallback? onTap;
  final GrassBagGlassTier tier;
  final IconData? icon;
  final double height;
  final bool insideGlass;
  final bool destructive;
  final bool accentForeground;
  final bool enabled;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final active = enabled && onTap != null;
    final fg = destructive
        ? (t.isDark ? const Color(0xFFFF8F8B) : t.err)
        : (accentForeground ? (t.isDark ? t.primaryHi : t.primary) : t.text);
    final effectiveTier = resolveEffectiveGlassTier(context, tier);
    final isSolid = effectiveTier == GrassBagGlassTier.solid;
    final inRefractiveGlass = _isInsideRefractiveGlass(context);
    final inSolidCard =
        InheritedGlassSurfaceStyle.maybeOf(context) == GlassSurfaceStyle.solid;
    final renderAsSolidCapsule = isSolid || insideGlass || inSolidCard || inRefractiveGlass;
    final useOwn = !renderAsSolidCapsule;
    final nestedInGlass = (insideGlass || inRefractiveGlass) && !isSolid;

    final Color solidBg = destructive
        ? t.errSoft
        : (accentForeground
            ? (nestedInGlass
                ? t.primary.withValues(alpha: t.isDark ? 0.22 : 0.13)
                : t.primarySoft)
            : (nestedInGlass
                ? (t.isDark
                    ? Colors.white.withValues(alpha: 0.12)
                    : Colors.black.withValues(alpha: 0.075))
                : (t.isDark
                    ? Colors.white.withValues(alpha: 0.10)
                    : const Color(0x14162E42))));

    final Color glassTint;
    if (destructive) {
      glassTint = t.err.withValues(alpha: t.isDark ? 0.24 : 0.13);
    } else if (accentForeground) {
      glassTint = t.isDark
          ? Color.lerp(const Color(0xFF1A2231), t.primary, 0.24)!.withValues(alpha: 0.44)
          : Color.lerp(const Color(0xFFF9FCFF), t.primary, 0.12)!.withValues(alpha: 0.40);
    } else if (t.isDark) {
      glassTint = const Color(0xFF1A2231).withValues(alpha: 0.40);
    } else {
      glassTint = const Color(0xFFF9FCFF).withValues(alpha: 0.34);
    }

    final compact = height <= 34;
    final clampedScaler = compact
        ? MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.2)
        : null;
    final labelRow = Padding(
      padding: padding,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (icon != null) ...[
            Icon(icon, size: compact ? 14 : 16, color: fg),
            SizedBox(width: compact ? 4.5 : 6),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textScaler: clampedScaler,
              style: TextStyle(
                fontSize: compact ? 12.2 : 13.5,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.15,
                color: fg,
              ),
            ),
          ),
        ],
      ),
    );

    final isFrosted = effectiveTier == GrassBagGlassTier.frosted;
    final s = resolveAmbientGlassOpticalStrength(context);
    final materialize =
        context.dependOnInheritedWidgetOfExactType<GrassBagMaterializeScope>();
    final buttonMaterializeAnim =
        (materialize?.fadeForeground ?? false) ? materialize?.animation : null;
    final buttonMaterializeVis = buttonMaterializeAnim == null &&
            (materialize?.fadeForeground ?? false)
        ? GrassBagMaterializeScope.progressOf(context)
        : 1.0;

    if (!renderAsSolidCapsule &&
        GrassBagGlassConfig.useWebOpticalLiquidEngine &&
        effectiveTier == GrassBagGlassTier.liquid) {
      var secondaryStyle = GrassBagWebGlassStyle.button(
        t,
        effectiveTier,
        surfaceColor: destructive
            ? t.err.withValues(alpha: t.isDark ? 0.24 : 0.14)
            : (accentForeground
                ? t.primary.withValues(alpha: t.isDark ? 0.20 : 0.12)
                : null),
        opticalStrength: s,
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
      );
      final maxRefractionH = math.min(secondaryStyle.refractionHeight, height * 0.40);
      if (secondaryStyle.refractionHeight > maxRefractionH) {
        secondaryStyle = secondaryStyle.copyWith(refractionHeight: maxRefractionH);
      }
      return Semantics(
        button: true,
        enabled: active,
        label: label,
        child: GrassBagWebInteractiveGlassButton(
          style: secondaryStyle,
          isCapsule: true,
          isCircle: false,
          height: height,
          enabled: active,
          visibility: buttonMaterializeVis,
          materializeAnimation: buttonMaterializeAnim,
          haptic: false,
          suppressStretch: isGrassBagLongPressActive(context),
          onTap: active
              ? () {
                  if (destructive) {
                    GrassBagHaptics.destructive();
                  } else {
                    GrassBagHaptics.selection();
                  }
                  onTap?.call();
                }
              : null,
          child: labelRow,
        ),
      );
    }

    if (!renderAsSolidCapsule &&
        GrassBagGlassConfig.useKyantLiquidEngine &&
        effectiveTier == GrassBagGlassTier.liquid) {
      var secondaryStyle = KyantLiquidGlassStyle.button(
        t,
        effectiveTier,
        surfaceColor: destructive
            ? t.err.withValues(alpha: t.isDark ? 0.24 : 0.14)
            : (accentForeground
                ? t.primary.withValues(alpha: t.isDark ? 0.20 : 0.12)
                : null),
        opticalStrength: s,
        reduceDispersion: GrassBagGlassConfig.shouldReduceKyantDispersion,
      );
      final maxRefractionH = math.min(secondaryStyle.refractionHeight, height * 0.40);
      if (secondaryStyle.refractionHeight > maxRefractionH) {
        secondaryStyle = secondaryStyle.copyWith(refractionHeight: maxRefractionH);
      }
      return Semantics(
        button: true,
        enabled: active,
        label: label,
        child: KyantInteractiveGlassButton(
          style: secondaryStyle,
          isCapsule: true,
          isCircle: false,
          height: height,
          enabled: active,
          visibility: buttonMaterializeVis,
          materializeAnimation: buttonMaterializeAnim,
          haptic: false,
          suppressStretch: isGrassBagLongPressActive(context),
          onTap: active
              ? () {
                  if (destructive) {
                    GrassBagHaptics.destructive();
                  } else {
                    GrassBagHaptics.selection();
                  }
                  onTap?.call();
                }
              : null,
          child: labelRow,
        ),
      );
    }

    final glassSettings = renderAsSolidCapsule
        ? null
        : LiquidGlassSettings(
            bodyMode: GlassBodyMode.clear,
            glassColor: glassTint,
            blur: isFrosted ? 8.0 : (kIsWeb ? 6.5 : 2.5),
            frost: 0.0,
            frostOpacity: 0.0,
            thickness: isFrosted ? 1.0 : (14.0 + 6.0 * s),
            refractiveIndex: isFrosted ? 1.01 : (1.16 + 0.08 * s),
            lensModel: GlassLensModel.paraxial,
            chromaticAberration: 0.0,
            saturation: isFrosted ? 1.0 : (1.22 + 0.16 * s),
            lightAngle: 0.75 * math.pi,
            lightIntensity: kIsWeb && !isFrosted ? 0.12 : 0.0,
            ambientStrength: 0.0,
            fresnelStrength: kIsWeb && !isFrosted ? 0.28 : 0.0,
            edgeAbsorption: 0.0,
            rimLight: isFrosted ? 0.30 : (0.66 + 0.24 * s),
            rimShade: t.isDark ? 0.0 : 0.18,
            bodyShade: 0.0,
            whitenGated: !t.isDark,
            specularSharpness: GlassSpecularSharpness.medium,
            shadow: t.isDark
                ? const []
                : const [
                    BoxShadow(
                      color: Color(0x10000000),
                      blurRadius: 12,
                      blurStyle: BlurStyle.outer,
                      offset: Offset(0, 3),
                    ),
                  ],
          );

    final inScrollable = Scrollable.maybeOf(context) != null;
    final longPressActive = isGrassBagLongPressActive(context);
    final isDesktopPointer = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux);
    return Semantics(
      button: true,
      enabled: active,
      label: label,
      child: GlassButton.custom(
        onTap: () {
          if (!active) return;
          if (destructive) {
            GrassBagHaptics.destructive();
          } else {
            GrassBagHaptics.selection();
          }
          onTap?.call();
        },
        enabled: active,
        height: height,
        shape: const LiquidRoundedRectangle(borderRadius: 999),
        useOwnLayer: useOwn,
        quality: renderAsSolidCapsule ? null : GrassBagGlassConfig.chromeQualityFor(effectiveTier),
        surfaceStyle: renderAsSolidCapsule ? GlassSurfaceStyle.solid : GlassSurfaceStyle.glass,
        style: GlassButtonStyle.filled,
        color: renderAsSolidCapsule ? solidBg : null,
        settings: glassSettings,
        interactionScale: (isDesktopPointer || inScrollable || longPressActive) ? 1.0 : 1.025,
        stretch: (isDesktopPointer || inScrollable || longPressActive || !useOwn) ? 0.0 : 0.12,
        persistPressOnDrag: !inScrollable,
        anchorStretch: true,
        ambientBaseLight: isDesktopPointer ? (t.isDark ? 0.075 : 0.10) : null,
        pressLightColor: Colors.white.withValues(alpha: t.isDark ? 0.56 : 0.72),
        glowRadius: (isDesktopPointer || inScrollable) ? 0.0 : 0.82,
        glowBlurRadius: 6.0,
        glowOpacity: 0.48,
        glowColor: (isDesktopPointer || inScrollable)
            ? Colors.transparent
            : Color.lerp(Colors.white, destructive ? t.err : t.primaryHi, 0.22)!
                .withValues(alpha: 0.15),
        child: labelRow,
      ),
    );
  }
}

/// Signature Apple iOS 26 continuous superellipse icon badge with luminous vertical sheen
/// and hairline inner specular edge (concentric geometry, zero boxy Android corners!).
class GrassBagSquircleIcon extends StatelessWidget {
  const GrassBagSquircleIcon({
    super.key,
    required this.icon,
    required this.color,
    this.size = 34,
    this.iconSize = 17,
    this.filled = false,
    this.foregroundColor,
  });

  final IconData icon;
  final Color color;
  final double size;
  final double iconSize;
  final bool filled;
  final Color? foregroundColor;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final radius = size * 0.30;

    // Normalize luminous chromatic Dark-mode filled badges into rich Apple jewel pigments
    // so white glyphs stay uniformly crisp (>= 4.2:1) instead of flipping randomly to black!
    final hsl = HSLColor.fromColor(color);
    final isChromatic = hsl.saturation >= 0.08;
    final Color baseColor;
    if (filled && t.isDark && isChromatic && hsl.lightness > 0.42) {
      baseColor = hsl.withLightness(0.42).toColor();
    } else {
      baseColor = color;
    }

    final topCol = filled
        ? Color.lerp(baseColor, Colors.white, t.isDark ? 0.14 : 0.20)!
        : baseColor.withValues(alpha: t.isDark ? 0.30 : 0.21);
    final botCol = filled
        ? Color.lerp(baseColor, Colors.black, t.isDark ? 0.16 : 0.10)!
        : baseColor.withValues(alpha: t.isDark ? 0.12 : 0.085);

    final Color fgColor;
    if (foregroundColor != null) {
      fgColor = foregroundColor!;
    } else if (filled) {
      final baseLum = baseColor.computeLuminance();
      if (!isChromatic && baseLum > 0.55) {
        fgColor = t.onPrimary;
      } else if (!t.isDark && baseLum > 0.62) {
        fgColor = const Color(0xFF0F1C26);
      } else {
        fgColor = Colors.white;
      }
    } else {
      fgColor = color;
    }

    final box = Container(
      width: size,
      height: size,
      decoration: ShapeDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: filled ? [topCol, baseColor, botCol] : [topCol, botCol],
          stops: filled ? const [0.0, 0.55, 1.0] : null,
        ),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(radius),
          side: filled
              ? BorderSide(
                  color: Colors.white.withValues(alpha: t.isDark ? 0.22 : 0.34),
                  width: 0.6,
                )
              : BorderSide.none,
        ),
        shadows: filled
            ? [
                BoxShadow(
                  color: baseColor.withValues(alpha: t.isDark ? 0.28 : 0.20),
                  blurRadius: 10,
                  offset: const Offset(0, 3),
                ),
              ]
            : null,
      ),
      child: Icon(
        icon,
        size: iconSize,
        color: fgColor,
      ),
    );
    return box;
  }
}

/// Lightweight pure-gradient top-edge scroll feather placed BEHIND floating Liquid Glass
/// navigation bars ([GrassBagUnifiedHeader] and [GrassBagShell]):
/// - Zero extra full-width `BackdropFilter` GPU readbacks per scroll frame (rock-solid 120Hz!)
/// - Whisper-clear alpha curve keeps status-bar glyphs legible while letting scrolled content
///   pass visibly right beneath the floating crystal nav pills for real live refraction!
class GrassBagScrollEdgeMist extends StatelessWidget {
  const GrassBagScrollEdgeMist({
    super.key,
    required this.tier,
    required this.topPad,
    this.extraHeight = 0.0,
    this.scrollProgress = 1.0,
    this.scrollProgressListenable,
    this.bottomEdge = false,
    this.hard = false,
    this.protectStatusBar = false,
  });

  final GrassBagGlassTier tier;
  final double topPad;
  final double extraHeight;

  /// Scroll-coupled legibility factor in `0.0..1.0`:
  /// - `0.0` at top of canvas / empty chat: whisper-light status-bar veil so chrome stays airy
  /// - `1.0` once content scrolls under the floating header: full Apple HIG `.soft` edge curtain
  final double scrollProgress;
  final ValueListenable<double>? scrollProgressListenable;

  /// Flips the curtain vertically for bottom floating docks (Apple HIG bottom scroll edge effect).
  final bool bottomEdge;

  /// Uses Apple HIG `.scrollEdgeEffectStyle(.hard)` sharper legibility fade for dense lists.
  final bool hard;

  /// Keep OS symbols readable where the chat itself reaches the status bar.
  /// The lower part still fades to the actual scrolled glass backdrop.
  final bool protectStatusBar;

  Widget _buildMist(BuildContext context, double progress) {
    final t = GrassBagTokens.of(context);
    final effectiveTier = resolveEffectiveGlassTier(context, tier);
    final isSolid = effectiveTier == GrassBagGlassTier.solid;
    final p = progress.clamp(0.0, 1.0);
    final hasStatusBar = topPad > 4.0;
    final baseTop = hasStatusBar ? topPad : 0.0;
    final extra = extraHeight.clamp(0.0, 240.0);
    // Apple HIG `.scrollEdgeEffectStyle(.soft / .hard)` + UiUi `ScrollEdgeEffectView`:
    // At rest (`p == 0`, including Home Layout E empty gallery), stays whisper-clear so the
    // canvas breathes untouched; as content scrolls underneath (`p -> 1`), smoothly extends
    // `effectOverhang = 40pt` below the floating bar to feather sharp scrolled text away before
    // it reaches the Regular Liquid Glass title pill — zero hard seam, zero muddy bar!
    final capH = baseTop + (isSolid ? 76.0 : 94.0) + extra * 0.85;
    final sStatus = ((baseTop + 4.0) / capH).clamp(0.14, 0.44);
    final sMidBar = ((baseTop + 42.0 + extra * (hard ? 0.48 : 0.35)) / capH)
        .clamp(sStatus + 0.14, 0.72);
    final sBelowBar = ((baseTop + 68.0 + extra * (hard ? 0.76 : 0.65)) / capH)
        .clamp(sMidBar + 0.10, 0.90);
    final isLiquid = effectiveTier == GrassBagGlassTier.liquid;
    final restAlphas = isSolid
        ? const [0.68, 0.42, 0.14, 0.0, 0.0]
        : isLiquid
            ? (t.isDark
                ? const [0.10, 0.03, 0.0, 0.0, 0.0]
                : const [0.08, 0.02, 0.0, 0.0, 0.0])
            : (t.isDark
                ? const [0.36, 0.18, 0.05, 0.0, 0.0]
                : const [0.30, 0.14, 0.04, 0.0, 0.0]);
    final scrolledAlphas = protectStatusBar && isLiquid && hasStatusBar
        ? const [0.96, 0.90, 0.46, 0.14, 0.0]
        : isSolid
        ? (t.isDark
            ? const [0.96, 0.88, 0.62, 0.22, 0.0]
            : const [0.97, 0.90, 0.64, 0.24, 0.0])
        : isLiquid
            // Apple UIScrollEdgeEffect.Style.soft / .hard feathering behind Regular Liquid Glass:
            // softens scrolling prose cleanly behind the floating bar while preserving ambient
            // color warmth for bevel refraction!
            ? (hard
                ? (t.isDark
                    ? const [0.50, 0.42, 0.30, 0.10, 0.0]
                    : const [0.48, 0.40, 0.28, 0.09, 0.0])
                : (t.isDark
                    ? const [0.48, 0.38, 0.24, 0.07, 0.0]
                    : const [0.46, 0.36, 0.22, 0.06, 0.0]))
            : hard
                ? (t.isDark
                    ? const [0.95, 0.86, 0.56, 0.20, 0.0]
                    : const [0.95, 0.84, 0.52, 0.18, 0.0])
                : (t.isDark
                    ? const [0.92, 0.80, 0.48, 0.16, 0.0]
                    : const [0.92, 0.78, 0.44, 0.14, 0.0]);

    double lerpAlpha(int i) =>
        restAlphas[i] + (scrolledAlphas[i] - restAlphas[i]) * p;
    final baseColor = bottomEdge ? t.bgBottom : t.bgTop;

    return IgnorePointer(
      child: SizedBox(
        height: capH,
        width: double.infinity,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: bottomEdge ? Alignment.bottomCenter : Alignment.topCenter,
              end: bottomEdge ? Alignment.topCenter : Alignment.bottomCenter,
              colors: [
                baseColor.withValues(alpha: lerpAlpha(0)),
                baseColor.withValues(alpha: lerpAlpha(1)),
                baseColor.withValues(alpha: lerpAlpha(2)),
                baseColor.withValues(alpha: lerpAlpha(3)),
                baseColor.withValues(alpha: lerpAlpha(4)),
              ],
              stops: [0.0, sStatus, sMidBar, sBelowBar, 1.0],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final listenable = scrollProgressListenable;
    if (listenable == null) {
      return _buildMist(context, scrollProgress);
    }
    return ValueListenableBuilder<double>(
      valueListenable: listenable,
      builder: (ctx, p, _) => _buildMist(ctx, p),
    );
  }
}

/// Zero-boilerplate vertical scroll progress tracker (`0.0` at rest -> `1.0` after [threshold]px)
/// that drives `GrassBagUnifiedHeader`'s Apple iOS 26 `.scrollEdgeEffectStyle(.soft)` mist
/// and optional large-to-inline title morph without rebuilding the page tree!
class GrassBagScrollProgressHost extends StatefulWidget {
  const GrassBagScrollProgressHost({
    super.key,
    required this.builder,
    this.threshold = 32.0,
  });

  final Widget Function(BuildContext context, ValueListenable<double> scrollProgress) builder;
  final double threshold;

  @override
  State<GrassBagScrollProgressHost> createState() => _GrassBagScrollProgressHostState();
}

class _GrassBagScrollProgressHostState extends State<GrassBagScrollProgressHost> {
  final ValueNotifier<double> _progress = ValueNotifier<double>(0.0);

  void _sync(ScrollMetrics metrics) {
    final dist = (metrics.pixels - metrics.minScrollExtent).clamp(0.0, double.infinity);
    final next = (dist / widget.threshold).clamp(0.0, 1.0);
    final prev = _progress.value;
    if ((prev - next).abs() > 0.025 || (next == 0.0 && prev != 0.0) || (next == 1.0 && prev != 1.0)) {
      _progress.value = next;
    }
  }

  @override
  void dispose() {
    _progress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollNotification>(
      onNotification: (n) {
        if (n.depth == 0 && n.metrics.axis == Axis.vertical) {
          _sync(n.metrics);
        }
        return false;
      },
      child: NotificationListener<ScrollMetricsNotification>(
        onNotification: (n) {
          if (n.depth == 0 && n.metrics.axis == Axis.vertical) {
            _sync(n.metrics);
          }
          return false;
        },
        child: widget.builder(context, _progress),
      ),
    );
  }
}

/// Apple iOS 26 Settings-style large header title (`30pt` bold) that smoothly yields to the
/// centered inline header title as the list scrolls upward.
class GrassBagLargeScrollTitle extends StatelessWidget {
  const GrassBagLargeScrollTitle({
    super.key,
    required this.title,
    this.subtitle,
    this.scrollProgressListenable,
    this.padding = const EdgeInsets.fromLTRB(4, 2, 4, 14),
  });

  final String title;
  final String? subtitle;
  final ValueListenable<double>? scrollProgressListenable;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final content = Padding(
      padding: padding,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 30,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.7,
              height: 1.12,
              color: t.text,
            ),
          ),
          if (subtitle != null && subtitle!.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              subtitle!,
              style: TextStyle(
                fontSize: 13.5,
                height: 1.35,
                color: t.text2,
              ),
            ),
          ],
        ],
      ),
    );
    final listenable = scrollProgressListenable;
    if (listenable == null) return content;
    return ValueListenableBuilder<double>(
      valueListenable: listenable,
      child: content,
      builder: (_, p, child) {
        // Strictly finish fading out BEFORE GrassBagUnifiedHeader's inline title fades in (0.55..1.0)
        // so both titles NEVER collide or double-vision mid-scroll!
        final fade = (1.0 - ((p - 0.05) / 0.42).clamp(0.0, 1.0)).clamp(0.0, 1.0);
        return GrassBagControlledOpacity(
          opacity: fade,
          child: child,
        );
      },
    );
  }
}

/// Symmetrical dead-center Liquid Glass header used on ALL secondary pages
/// (Settings, Session Detail, Terminal, All Features, Official WebUI, Permissions, Features).
/// Uses a centered [Stack] so 2-button trailing clusters NEVER pull the title pill off-center!
class GrassBagUnifiedHeader extends StatelessWidget {
  const GrassBagUnifiedHeader({
    super.key,
    required this.title,
    required this.tier,
    required this.onBack,
    this.subtitle,
    this.trailing,
    this.platformViewBackdrop = false,
    this.glassTitlePill = true,
    this.alignTitleLeading = false,
    this.floating = true,
    this.wideTrailing,
    this.minTrailingSlots,
    this.scrollProgressListenable,
    this.revealTitleOnScroll = false,
  });

  final String title;
  final String? subtitle;
  final GrassBagGlassTier tier;
  final VoidCallback onBack;
  final Widget? trailing;
  final bool platformViewBackdrop;
  final bool glassTitlePill;
  final bool alignTitleLeading;
  final bool floating;
  final bool? wideTrailing;
  final int? minTrailingSlots;
  final ValueListenable<double>? scrollProgressListenable;
  final bool revealTitleOnScroll;

  static int _trailingItemCount(Widget? trailing) {
    if (trailing == null) return 0;
    if (trailing is Row) {
      var count = 0;
      for (final child in trailing.children) {
        if (child is SizedBox) continue;
        // Count text pills as 2 slots so `[PillButton, CircleButton]` reserves full 148px clearance
        // and NEVER collides with the centered title pill!
        if (child is GrassBagGlassPillButton || child is GrassBagSecondaryGlassButton) {
          count += 2;
        } else {
          count += 1;
        }
      }
      return count;
    }
    return 1;
  }

  @override
  Widget build(BuildContext context) {
    if (GrassBagAppleNativeUi.isMacOs) {
      return ValueListenableBuilder<bool>(
        valueListenable: GrassBagAppleNativeUi.macWindowFullScreen,
        builder: (ctx, isFull, _) => _buildHeader(ctx, isMacFullScreen: isFull),
      );
    }
    return _buildHeader(context, isMacFullScreen: false);
  }

  Widget _buildHeader(BuildContext context, {required bool isMacFullScreen}) {
    final t = GrassBagTokens.of(context);
    final effectiveTier = resolveEffectiveGlassTier(context, tier);
    final metrics = GbViewportMetrics.of(
      context,
      isMacFullScreenOverride: isMacFullScreen,
    );
    final chromeScope = GbWindowChromeScope.maybeOf(context);
    final reserveMacTitlebar = chromeScope?.reserveMacTitlebar ?? true;
    final showDragStrip = chromeScope?.showWindowDragStrip ?? reserveMacTitlebar;
    final viewPad = metrics.viewPadding;
    final macTitlebarH = reserveMacTitlebar ? metrics.macTitlebarHeight : 0.0;
    final topPad = metrics.isMacOs ? macTitlebarH : metrics.effectiveTopInset;
    final topMargin = topPad + (metrics.isMacOs ? 6.0 : 12.0);
    final leftPad = 12.0 + viewPad.left;
    final rightPad = 12.0 + viewPad.right;
    final rawTrailingCount = _trailingItemCount(trailing);
    final trailingCount = minTrailingSlots != null && minTrailingSlots! > rawTrailingCount
        ? minTrailingSlots!
        : rawTrailingCount;
    final hasExtraWideTrailing = trailingCount >= 3;
    final hasWideTrailing = wideTrailing ??
        (trailingCount >= 2 ||
            trailing is GrassBagGlassPillButton ||
            trailing is GrassBagSecondaryGlassButton);
    final clampedTitleScaler =
        MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.15);
    // Apply `textScaler` directly on each Text instead of wrapping `MediaQuery.of(context)`
    // so IME `viewInsets` ticks NEVER rebuild every glass header at 120Hz!
    final bool useLeadingPlainTitle = alignTitleLeading && !glassTitlePill;
    final titleContent = AnimatedSwitcher(
      duration: GrassBagMotion.duration(context, const Duration(milliseconds: 210)),
      switchInCurve: GrassBagMotion.nonOverlappingInCurve,
      switchOutCurve: GrassBagMotion.nonOverlappingOutCurve,
      child: Column(
        key: ValueKey('$title|${subtitle ?? ''}|$useLeadingPlainTitle'),
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment:
            useLeadingPlainTitle ? CrossAxisAlignment.start : CrossAxisAlignment.center,
        children: [
          Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: useLeadingPlainTitle ? TextAlign.start : TextAlign.center,
            textScaler: clampedTitleScaler,
            style: useLeadingPlainTitle
                ? TextStyle(
                    fontSize: 25,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.55,
                    height: 1.1,
                    color: t.text,
                  )
                : TextStyle(
                    fontSize: subtitle != null && subtitle!.isNotEmpty ? 13.5 : 15,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.2,
                    height: 1.15,
                    color: t.text,
                  ),
          ),
          if (subtitle != null && subtitle!.isNotEmpty)
            Text(
              subtitle!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: useLeadingPlainTitle ? TextAlign.start : TextAlign.center,
              textScaler: clampedTitleScaler,
              style: TextStyle(
                fontSize: 11.0,
                fontWeight: FontWeight.w500,
                height: 1.15,
                color: t.text2,
              ),
            ),
        ],
      ),
    );

    final rawHeaderRow = Padding(
      padding: EdgeInsets.fromLTRB(leftPad, topMargin, rightPad, 10),
      child: SizedBox(
        height: 44,
        child: GrassBagGlassBarLayer(
          tier: tier,
          platformViewBackdrop: platformViewBackdrop,
          child: useLeadingPlainTitle
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    GrassBagGlassCircleButton(
                      icon: CupertinoIcons.chevron_back,
                      tooltip: '返回',
                      tier: tier,
                      iconSize: 20.5,
                      useOwnLayer: false,
                      platformViewBackdrop: platformViewBackdrop,
                      onTap: onBack,
                    ),
                    const SizedBox(width: 13),
                    Expanded(
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: titleContent,
                      ),
                    ),
                    if (trailing != null) ...[
                      const SizedBox(width: 8),
                      trailing!,
                    ],
                  ],
                )
              : LayoutBuilder(
            builder: (context, constraints) {
              // Keep title pill dead-center whenever viewport width accommodates symmetric margins;
              // gracefully widen right clearance for 2-3 trailing action buttons so pills NEVER collide!
              final EdgeInsets titlePadding;
              if (hasExtraWideTrailing) {
                titlePadding = constraints.maxWidth >= 480
                    ? const EdgeInsets.symmetric(horizontal: 148.0)
                    : const EdgeInsets.only(left: 54.0, right: 148.0);
              } else if (hasWideTrailing) {
                titlePadding = constraints.maxWidth >= 380
                    ? const EdgeInsets.symmetric(horizontal: 104.0)
                    : const EdgeInsets.only(left: 54.0, right: 104.0);
              } else {
                titlePadding = const EdgeInsets.symmetric(horizontal: 54.0);
              }
              return Stack(
                alignment: Alignment.center,
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: GrassBagGlassCircleButton(
                      icon: CupertinoIcons.chevron_back,
                      tooltip: '返回',
                      tier: tier,
                      iconSize: 20.5,
                      useOwnLayer: false,
                      platformViewBackdrop: platformViewBackdrop,
                      onTap: onBack,
                    ),
                  ),
                  AnimatedPadding(
                    duration: GrassBagMotion.duration(
                      context,
                      const Duration(milliseconds: 160),
                    ),
                    curve: Curves.easeOutCubic,
                    padding: titlePadding,
                    child: () {
                      final useScrollReveal =
                          revealTitleOnScroll && scrollProgressListenable != null;
                      final Widget resolvedTitleVisual = glassTitlePill
                          ? GrassBagGlass(
                              tier: tier,
                              borderRadius: 999,
                              height: 44,
                              // Own layer when scroll-revealed so grouped GrassBagGlassBarLayer SDF
                              // never snaps on at 100% refraction at alpha=0.006!
                              useOwnLayer: platformViewBackdrop || useScrollReveal,
                              platformViewBackdrop: platformViewBackdrop,
                              padding: const EdgeInsets.symmetric(horizontal: 18),
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(minWidth: 52),
                                child: Center(
                                  widthFactor: 1.0,
                                  child: titleContent,
                                ),
                              ),
                            )
                          : titleContent;
                      if (useScrollReveal) {
                        final reduceMotion = GrassBagMotion.reduceMotion(context);
                        return ValueListenableBuilder<double>(
                          valueListenable: scrollProgressListenable!,
                          child: resolvedTitleVisual,
                          builder: (_, p, child) {
                            final alpha = ((p - 0.55) / 0.45).clamp(0.0, 1.0);
                            if (alpha <= 0.005) return const SizedBox.shrink();
                            final dy = reduceMotion ? 0.0 : (1.0 - alpha) * 4.0;
                            return Transform.translate(
                              offset: Offset(0, dy),
                              child: GrassBagMaterializeTransition(
                                animation: AlwaysStoppedAnimation<double>(alpha),
                                tier: tier,
                                scaleFrom: 1.0,
                                contentSigma: 0.0,
                                child: child!,
                              ),
                            );
                          },
                        );
                      }
                      return resolvedTitleVisual;
                    }(),
                  ),
                  if (trailing != null)
                    Align(
                      alignment: Alignment.centerRight,
                      child: trailing!,
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );

    final headerRow = CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        const SingleActivator(LogicalKeyboardKey.bracketLeft, meta: true): onBack,
      },
      child: (metrics.isMacOs && showDragStrip && !isMacFullScreen)
          ? Stack(
              clipBehavior: Clip.none,
              children: [
                const Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: GbMacTitlebarStrip(height: 28),
                ),
                rawHeaderRow,
              ],
            )
          : rawHeaderRow,
    );

    if (platformViewBackdrop || !floating) return headerRow;

    // `Clip.none` preserves the full bottom feather tail of `GrassBagScrollEdgeMist`
    // (height `topPad + 82`) instead of slicing it cleanly off at `headerRow` (`topPad + 66`).
    return Stack(
      clipBehavior: Clip.none,
      children: [
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: GrassBagScrollEdgeMist(
            tier: effectiveTier,
            topPad: topPad,
            scrollProgressListenable: scrollProgressListenable,
          ),
        ),
        if (useLeadingPlainTitle && scrollProgressListenable != null)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: ValueListenableBuilder<double>(
              valueListenable: scrollProgressListenable!,
              builder: (_, p, __) {
                final clamped = p.clamp(0.0, 1.0);
                if (clamped <= 0.005) return const SizedBox.shrink();
                final headerBottom = topMargin + 44.0;
                final veilH = headerBottom + 28.0;
                final sSolid = ((headerBottom + 2.0) / veilH).clamp(0.0, 0.90);
                final sMid = ((headerBottom + 14.0) / veilH).clamp(sSolid + 0.02, 0.96);
                return IgnorePointer(
                  child: SizedBox(
                    height: veilH,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [
                            t.bgTop.withValues(alpha: 0.99 * clamped),
                            t.bgTop.withValues(alpha: 0.97 * clamped),
                            t.bgTop.withValues(alpha: 0.52 * clamped),
                            t.bgTop.withValues(alpha: 0.0),
                          ],
                          stops: [0.0, sSolid, sMid, 1.0],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        headerRow,
      ],
    );
  }
}

/// Lightweight status dot that renders as a static circle when idle (zero tickers)
/// and gently breathes when `pulsing == true` (e.g. connecting / bootstrapping).
class GrassBagStatusDot extends StatefulWidget {
  const GrassBagStatusDot({
    super.key,
    required this.color,
    this.size = 7.0,
    this.pulsing = false,
    this.border,
  });

  final Color color;
  final double size;
  final bool pulsing;
  final BoxBorder? border;

  @override
  State<GrassBagStatusDot> createState() => _GrassBagStatusDotState();
}

// Idle and thermal suspension dispose the controller. A subsequent connection
// can create a new one in the same State, even though only one runs at a time.
class _GrassBagStatusDotState extends State<GrassBagStatusDot>
    with TickerProviderStateMixin {
  AnimationController? _ctrl;
  bool _routeCurrent = true;
  bool _animationsEnabled = true;

  @override
  void initState() {
    super.initState();
    GrassBagGlassConfig.thermalReliefLevelNotifier.addListener(_onThermalReliefChanged);
  }

  void _onThermalReliefChanged() {
    if (!mounted) return;
    final prevCtrl = _ctrl;
    _syncController();
    if ((prevCtrl == null) != (_ctrl == null)) {
      setState(() {});
    }
  }

  void _syncController() {
    // Only spin an infinite pulse ticker on real app bindings when this route is foremost,
    // OS animations are enabled, and device is not in severe/moderate thermal relief —
    // prevents floating glass bars from re-blurring at 120Hz when warm and lets
    // flutter_test `pumpAndSettle()` finish cleanly!
    final thermalPaused = GrassBagGlassConfig.thermalReliefLevel >= 2;
    final canAnimate =
        widget.pulsing && !thermalPaused && WidgetsBinding.instance is WidgetsFlutterBinding;
    if (!canAnimate) {
      _ctrl?.dispose();
      _ctrl = null;
      return;
    }
    _ctrl ??= AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    );
    if (_routeCurrent && _animationsEnabled) {
      if (!_ctrl!.isAnimating) {
        _ctrl!.repeat(reverse: true);
      }
    } else {
      if (_ctrl!.isAnimating) {
        _ctrl!.stop();
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    final nextEnabled =
        !GrassBagMotion.reduceMotion(context) && TickerMode.valuesOf(context).enabled;
    if (nextCurrent != _routeCurrent || nextEnabled != _animationsEnabled || _ctrl == null) {
      _routeCurrent = nextCurrent;
      _animationsEnabled = nextEnabled;
      _syncController();
    }
  }

  @override
  void didUpdateWidget(covariant GrassBagStatusDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pulsing != widget.pulsing) {
      _syncController();
    }
  }

  @override
  void dispose() {
    GrassBagGlassConfig.thermalReliefLevelNotifier.removeListener(_onThermalReliefChanged);
    _ctrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ctrl = _ctrl;
    if (ctrl == null) {
      return Container(
        width: widget.size,
        height: widget.size,
        decoration: BoxDecoration(
          color: widget.color,
          shape: BoxShape.circle,
          border: widget.border,
          boxShadow: widget.pulsing
              ? [
                  BoxShadow(
                    color: widget.color.withValues(alpha: 0.36),
                    blurRadius: 6.0,
                    spreadRadius: 0.4,
                  ),
                ]
              : null,
        ),
      );
    }
    // Isolate pulsing repaint inside RepaintBoundary + CustomPaint with bloom headroom
    // so 120Hz status breathing never clips its outer radial halo or dirties parent glass!
    final paintExtent = widget.size + 8.0;
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: OverflowBox(
        minWidth: paintExtent,
        maxWidth: paintExtent,
        minHeight: paintExtent,
        maxHeight: paintExtent,
        child: RepaintBoundary(
          child: CustomPaint(
            size: Size.square(paintExtent),
            painter: _PulsingStatusDotPainter(
              animation: ctrl,
              color: widget.color,
              dotSize: widget.size,
              border: widget.border,
            ),
          ),
        ),
      ),
    );
  }
}

class _PulsingStatusDotPainter extends CustomPainter {
  _PulsingStatusDotPainter({
    required this.animation,
    required this.color,
    required this.dotSize,
    this.border,
  }) : super(repaint: animation);

  final Animation<double> animation;
  final Color color;
  final double dotSize;
  final BoxBorder? border;

  final Paint _outerHaloPaint = Paint();
  final Paint _innerHaloPaint = Paint();
  final Paint _fillPaint = Paint();
  final Paint _borderPaint = Paint()..style = PaintingStyle.stroke;

  @override
  void paint(Canvas canvas, Size size) {
    final v = Curves.easeInOutSine.transform(animation.value);
    final center = Offset(size.width / 2, size.height / 2);
    final radius = dotSize / 2;
    if (v > 0.02) {
      // Soft two-ring radial bloom (zero GPU MaskFilter.blur offscreen pass per frame!)
      _outerHaloPaint.color = color.withValues(alpha: 0.14 * v);
      canvas.drawCircle(center, radius + 3.2 * v, _outerHaloPaint);
      _innerHaloPaint.color = color.withValues(alpha: 0.28 * v);
      canvas.drawCircle(center, radius + 1.5 * v, _innerHaloPaint);
    }
    _fillPaint.color = color.withValues(alpha: 0.48 + 0.52 * v);
    canvas.drawCircle(center, radius, _fillPaint);
    if (border is Border) {
      final top = (border! as Border).top;
      if (top.width > 0 && top.style != BorderStyle.none) {
        _borderPaint
          ..color = top.color
          ..strokeWidth = top.width;
        canvas.drawCircle(center, radius - top.width / 2, _borderPaint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _PulsingStatusDotPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.dotSize != dotSize ||
      oldDelegate.border != border ||
      oldDelegate.animation != animation;
}

/// Content-layer iOS 26 continuous superellipse card ([RoundedSuperellipseBorder]) harmonized
/// with [GrassBagGroupedSection]'s luminous translucent surface, specular rim, and soft depth.
class GrassBagCard extends StatelessWidget {
  const GrassBagCard({
    super.key,
    required this.child,
    this.padding,
    this.borderRadius = 24,
    this.color,
    this.elevated = true,
    this.interactive = false,
  });

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final double borderRadius;
  final Color? color;
  final bool elevated;
  final bool interactive;

  @override
  Widget build(BuildContext context) {
    final insetRadius = GrassBagMotion.concentricRadius(borderRadius, 6.0);
    return InheritedGlassSurfaceStyle(
      surfaceStyle: GlassSurfaceStyle.solid,
      child: _GrassBagSectionTileRadiusScope(
        radius: insetRadius,
        child: GrassBagFresnelGlassSurface(
          borderRadius: borderRadius,
          padding: padding,
          elevated: elevated,
          interactive: interactive,
          tintColor: color,
          child: child,
        ),
      ),
    );
  }
}

/// Concentric `16pt` continuous superellipse grouped section specifically designed for
/// inside floating `showGrassBagSheet` modals (`32pt` outer − `16px` padding = `16pt` inner;
/// carved translucent crystal glass well, auto-indented dividers, ZERO drop shadow).
class GrassBagSheetSection extends StatelessWidget {
  const GrassBagSheetSection({
    super.key,
    required this.children,
    this.header,
    this.footer,
    this.dividerIndent,
    this.borderRadius = 16,
    this.padding,
    this.clipBehavior = Clip.none,
    this.showDividers = true,
  });

  final List<Widget> children;
  final String? header;
  final String? footer;
  final double? dividerIndent;
  final double borderRadius;
  final EdgeInsetsGeometry? padding;
  final Clip clipBehavior;
  final bool showDividers;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      final item = children[i];
      rows.add(item);
      if (showDividers &&
          i < children.length - 1 &&
          item is! Divider &&
          children[i + 1] is! Divider) {
        final hasLeading = item is GrassBagListTile && item.leading != null;
        final indent = dividerIndent ?? (hasLeading ? 56.0 : 14.0);
        rows.add(
          Divider(
            height: 0.5,
            thickness: 0.5,
            indent: indent,
            endIndent: 14,
            color: t.sep,
          ),
        );
      }
    }

    final content = Padding(
      padding: padding ?? const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: rows,
      ),
    );

    final surface = InheritedGlassSurfaceStyle(
      surfaceStyle: GlassSurfaceStyle.solid,
      child: _GrassBagSectionTileRadiusScope(
        radius: math.max(10.0, borderRadius - 6.0),
        child: GrassBagFresnelGlassSurface(
          borderRadius: borderRadius,
          innerWell: true,
          clipBehavior: clipBehavior,
          child: content,
        ),
      ),
    );

    if (header == null && footer == null) return surface;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (header != null)
          Padding(
            padding: const EdgeInsets.only(left: 8, right: 8, bottom: 7),
            child: Text(
              header!,
              style: TextStyle(
                fontSize: 12.2,
                fontWeight: FontWeight.w600,
                letterSpacing: 0.10,
                color: t.text3,
              ),
            ),
          ),
        surface,
        if (footer != null)
          Padding(
            padding: const EdgeInsets.only(left: 6, right: 6, top: 6),
            child: Text(
              footer!,
              style: TextStyle(fontSize: 11.5, height: 1.38, color: t.text3),
            ),
          ),
      ],
    );
  }
}

/// Canonical iOS 26 continuous superellipse text input with smooth focus ring,
/// harmonized placeholder typography, and optional prefix/suffix/monospace styling.
/// Replaces all inconsistent raw `CupertinoTextField` / `TextField` inputs across sheets & settings.
class GrassBagTextField extends StatefulWidget {
  const GrassBagTextField({
    super.key,
    this.controller,
    this.focusNode,
    this.placeholder,
    this.onChanged,
    this.onSubmitted,
    this.keyboardType,
    this.textInputAction,
    this.obscureText = false,
    this.autofocus = false,
    this.enabled = true,
    this.readOnly = false,
    this.monospace = false,
    this.insideGlass = true,
    this.minLines,
    this.maxLines = 1,
    this.fontSize = 14,
    this.borderRadius = 14,
    this.padding = const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
    this.prefix,
    this.suffix,
    this.style,
    this.hasError = false,
    this.autofillHints,
  });

  final TextEditingController? controller;
  final FocusNode? focusNode;
  final String? placeholder;
  final ValueChanged<String>? onChanged;
  final ValueChanged<String>? onSubmitted;
  final TextInputType? keyboardType;
  final TextInputAction? textInputAction;
  final bool obscureText;
  final bool autofocus;
  final bool enabled;
  final bool readOnly;
  final bool monospace;
  final bool insideGlass;
  final int? minLines;
  final int? maxLines;
  final double fontSize;
  final double borderRadius;
  final EdgeInsetsGeometry padding;
  final Widget? prefix;
  final Widget? suffix;
  final TextStyle? style;
  final bool hasError;
  final Iterable<String>? autofillHints;

  @override
  State<GrassBagTextField> createState() => _GrassBagTextFieldState();
}

class _GrassBagTextFieldState extends State<GrassBagTextField> {
  FocusNode? _ownedFocus;
  bool _focused = false;

  FocusNode get _effectiveFocus => widget.focusNode ?? (_ownedFocus ??= FocusNode());

  @override
  void initState() {
    super.initState();
    _effectiveFocus.addListener(_onFocusChange);
    _focused = _effectiveFocus.hasFocus;
  }

  @override
  void didUpdateWidget(covariant GrassBagTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      (oldWidget.focusNode ?? _ownedFocus)?.removeListener(_onFocusChange);
      _effectiveFocus.addListener(_onFocusChange);
      _focused = _effectiveFocus.hasFocus;
    }
  }

  @override
  void dispose() {
    (widget.focusNode ?? _ownedFocus)?.removeListener(_onFocusChange);
    _ownedFocus?.dispose();
    super.dispose();
  }

  void _onFocusChange() {
    final next = _effectiveFocus.hasFocus;
    if (next != _focused && mounted) {
      setState(() => _focused = next);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    // Eliminate straight-ARGB `Color(0x0D0E1E32) <-> Colors.white` 50%-gray focus flash:
    // hold the resting recessed well tint in an outer DecoratedBox and animate ONLY a pure-white
    // alpha overlay with constant RGB channels + non-null 0-alpha resting shadow!
    final Color restingWellColor = widget.insideGlass
        ? (t.isDark
            ? Colors.white.withValues(alpha: 0.075)
            : (isSolid ? const Color(0xFFF3F6FA) : const Color(0x0D0E1E32)))
        : (t.isDark
            ? (isSolid ? t.cardSolid : t.cardSolid.withValues(alpha: 0.84))
            : Colors.white.withValues(alpha: isSolid ? 1.0 : 0.88));
    final double focusOverlayAlpha = widget.insideGlass
        ? (t.isDark ? (_focused ? 0.042 : 0.0) : (_focused ? 0.90 : 0.0))
        : (t.isDark ? (_focused ? 0.03 : 0.0) : (_focused && !isSolid ? 0.10 : 0.0));
    final effectiveRestingColor = widget.enabled
        ? restingWellColor
        : restingWellColor.withValues(alpha: restingWellColor.a * 0.65);
    final focusOverlayColor = Colors.white.withValues(
      alpha: widget.enabled ? focusOverlayAlpha : focusOverlayAlpha * 0.65,
    );
    final borderColor = widget.hasError
        ? t.err
        : (_focused
            ? t.primary.withValues(alpha: 0.78)
            : (t.isDark ? Colors.white.withValues(alpha: 0.16) : t.sepStrong));
    final resolvedStyle = widget.style ??
        TextStyle(
          fontSize: widget.fontSize,
          fontFamily:
              widget.monospace ? 'monospace' : Theme.of(context).textTheme.bodyMedium?.fontFamily,
          height: widget.monospace ? 1.45 : 1.35,
          color: widget.enabled ? t.text : t.text3,
        );

    final highContrast = MediaQuery.highContrastOf(context);
    final restingBorderColor = highContrast
        ? t.sepStrong
        : (isSolid
            ? (t.isDark ? Colors.white.withValues(alpha: 0.16) : t.sepStrong)
            : (t.isDark ? Colors.white.withValues(alpha: 0.08) : const Color(0x140E1E32)));
    final shadowSeed = widget.hasError ? t.err : t.primary;
    final targetShadowAlpha = _focused
        ? (isSolid ? 0.18 : (t.isDark ? 0.24 : 0.15))
        : 0.0;
    final fieldShape = RoundedSuperellipseBorder(
      borderRadius: BorderRadius.circular(widget.borderRadius),
    );
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: effectiveRestingColor,
        shape: fieldShape,
      ),
      child: AnimatedContainer(
        duration: GrassBagMotion.duration(context, const Duration(milliseconds: 160)),
        curve: Curves.easeOutCubic,
        decoration: ShapeDecoration(
          color: focusOverlayColor,
          shape: fieldShape,
          shadows: [
            BoxShadow(
              color: shadowSeed.withValues(alpha: targetShadowAlpha),
              blurRadius: isSolid ? 6 : 10,
              spreadRadius: 0.5,
              blurStyle: BlurStyle.outer,
            ),
          ],
        ),
        foregroundDecoration: ShapeDecoration(
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(widget.borderRadius),
            side: BorderSide(
              color: (_focused || widget.hasError) ? borderColor : restingBorderColor,
              width: (_focused || widget.hasError) ? 1.25 : (highContrast ? 1.1 : 0.65),
            ),
          ),
        ),
        child: CupertinoTextField(
        controller: widget.controller,
        focusNode: _effectiveFocus,
        placeholder: widget.placeholder,
        onChanged: widget.onChanged,
        onSubmitted: widget.onSubmitted,
        keyboardType: widget.keyboardType,
        textInputAction: widget.textInputAction,
        obscureText: widget.obscureText,
        autofillHints: widget.autofillHints,
        autocorrect: !(widget.monospace || widget.obscureText),
        enableSuggestions: !(widget.monospace || widget.obscureText),
        smartQuotesType: (widget.monospace || widget.obscureText)
            ? SmartQuotesType.disabled
            : SmartQuotesType.enabled,
        smartDashesType: (widget.monospace || widget.obscureText)
            ? SmartDashesType.disabled
            : SmartDashesType.enabled,
        autofocus: widget.autofocus,
        enabled: widget.enabled,
        readOnly: widget.readOnly,
        minLines: widget.minLines,
        maxLines: widget.obscureText ? 1 : widget.maxLines,
        cursorColor: t.primary,
        padding: widget.padding,
        prefix: widget.prefix,
        suffix: widget.suffix,
        style: resolvedStyle,
        contextMenuBuilder: buildGrassBagEditableContextMenu,
        placeholderStyle: TextStyle(
          fontSize: widget.fontSize,
          fontFamily: widget.monospace ? 'monospace' : Theme.of(context).textTheme.bodyMedium?.fontFamily,
          color: t.text3,
        ),
        decoration: const BoxDecoration(color: Colors.transparent),
      ),
      ),
    );
  }
}

/// Sleek iOS 26 capsule progress bar replacing raw Material [LinearProgressIndicator]s.
/// Supports both determinate (`value` in `0.0..1.0`) with smooth fill interpolation and
/// indeterminate (`value == null`) with a quiet luminous sliding shimmer capsule.
class GrassBagProgressBar extends StatefulWidget {
  const GrassBagProgressBar({
    super.key,
    this.value,
    this.height = 5.0,
    this.color,
    this.trackColor,
  });

  final double? value;
  final double height;
  final Color? color;
  final Color? trackColor;

  @override
  State<GrassBagProgressBar> createState() => _GrassBagProgressBarState();
}

class _GrassBagProgressBarState extends State<GrassBagProgressBar>
    with SingleTickerProviderStateMixin {
  AnimationController? _indetCtrl;
  bool _routeCurrent = true;
  bool _animationsEnabled = true;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    final nextEnabled =
        !GrassBagMotion.reduceMotion(context) && TickerMode.valuesOf(context).enabled;
    if (nextCurrent != _routeCurrent ||
        nextEnabled != _animationsEnabled ||
        (widget.value == null && _indetCtrl == null)) {
      _routeCurrent = nextCurrent;
      _animationsEnabled = nextEnabled;
      _syncIndeterminate();
    }
  }

  @override
  void didUpdateWidget(covariant GrassBagProgressBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((oldWidget.value == null) != (widget.value == null)) {
      _syncIndeterminate();
    }
  }

  void _syncIndeterminate() {
    if (widget.value == null) {
      _indetCtrl ??= AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 1250),
      );
      if (WidgetsBinding.instance is WidgetsFlutterBinding &&
          _routeCurrent &&
          _animationsEnabled) {
        if (!_indetCtrl!.isAnimating) {
          _indetCtrl!.repeat();
        }
      } else if (_indetCtrl!.isAnimating) {
        _indetCtrl!.stop();
      }
    } else {
      _indetCtrl?.stop();
      _indetCtrl?.dispose();
      _indetCtrl = null;
    }
  }

  @override
  void dispose() {
    _indetCtrl?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final fillCol = widget.color ?? t.primary;
    final bgCol = widget.trackColor ?? t.fill2;

    final hasTrack = bgCol.a > 0.01;
    final trackBorderColor = t.isDark
        ? Colors.white.withValues(alpha: 0.11)
        : Colors.white.withValues(alpha: 0.72);

    if (widget.value == null && _indetCtrl != null) {
      final luminousHighlight =
          Color.lerp(fillCol, Colors.white, t.isDark ? 0.38 : 0.30)!;
      return RepaintBoundary(
        child: Container(
          height: widget.height,
          width: double.infinity,
          decoration: ShapeDecoration(
            color: bgCol,
            shape: StadiumBorder(
              side: hasTrack
                  ? BorderSide(color: trackBorderColor, width: 0.5)
                  : BorderSide.none,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: LayoutBuilder(
            builder: (ctx, box) {
              final w = box.maxWidth.isFinite ? box.maxWidth : 200.0;
              final barW = (w * 0.36).clamp(44.0, 148.0);
              final capsule = SizedBox(
                width: barW,
                height: widget.height,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      colors: [
                        fillCol.withValues(alpha: 0.0),
                        fillCol.withValues(alpha: 0.65),
                        luminousHighlight,
                        fillCol.withValues(alpha: 0.72),
                        fillCol.withValues(alpha: 0.0),
                      ],
                      stops: const [0.0, 0.25, 0.56, 0.80, 1.0],
                    ),
                    borderRadius: BorderRadius.circular(999),
                  ),
                ),
              );
              return Align(
                alignment: Alignment.centerLeft,
                child: AnimatedBuilder(
                  animation: _indetCtrl!,
                  child: capsule,
                  builder: (_, child) {
                    final v = Curves.easeInOut.transform(_indetCtrl!.value);
                    final dx = -barW + (w + barW) * v;
                    return Transform.translate(
                      offset: Offset(dx, 0),
                      child: child,
                    );
                  },
                ),
              );
            },
          ),
        ),
      );
    }

    final clamped = (widget.value ?? 0.0).clamp(0.0, 1.0);
    return Container(
      height: widget.height,
      width: double.infinity,
      decoration: ShapeDecoration(
        color: bgCol,
        shape: StadiumBorder(
          side: hasTrack
              ? BorderSide(color: trackBorderColor, width: 0.5)
              : BorderSide.none,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      alignment: Alignment.centerLeft,
      child: AnimatedFractionallySizedBox(
        duration: GrassBagMotion.duration(context, const Duration(milliseconds: 240)),
        curve: Curves.easeOutCubic,
        widthFactor: clamped,
        heightFactor: 1.0,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.centerLeft,
              end: Alignment.centerRight,
              colors: [
                fillCol,
                Color.lerp(fillCol, Colors.white, t.isDark ? 0.28 : 0.22)!,
              ],
            ),
            borderRadius: BorderRadius.circular(999),
            boxShadow: clamped > 0.02
                ? [
                    BoxShadow(
                      color: fillCol.withValues(alpha: t.isDark ? 0.42 : 0.28),
                      blurRadius: 6,
                      offset: const Offset(0, 0),
                    ),
                  ]
                : null,
          ),
        ),
      ),
    );
  }
}

enum GrassBagBannerTone { info, ok, warn, error }

/// Continuous `18pt` superellipse status/alert banner harmonized with GrassBag's OKLCH palette.
class GrassBagStatusBanner extends StatelessWidget {
  const GrassBagStatusBanner({
    super.key,
    required this.tone,
    required this.message,
    this.title,
    this.icon,
    this.trailing,
    this.action,
    this.borderRadius = 18,
    this.padding = const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
  });

  final GrassBagBannerTone tone;
  final String? title;
  final String message;
  final IconData? icon;
  final Widget? trailing;
  final Widget? action;
  final double borderRadius;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final (accent, bg, defaultIcon) = switch (tone) {
      GrassBagBannerTone.ok => (t.ok, t.okSoft, CupertinoIcons.checkmark_circle_fill),
      GrassBagBannerTone.warn => (t.warn, t.warnSoft, CupertinoIcons.exclamationmark_circle_fill),
      GrassBagBannerTone.error => (t.err, t.errSoft, CupertinoIcons.exclamationmark_triangle_fill),
      GrassBagBannerTone.info => (t.primary, t.primarySoft, CupertinoIcons.info_circle_fill),
    };

    final highContrast = MediaQuery.highContrastOf(context);
    final bannerBox = Container(
      padding: padding,
      decoration: ShapeDecoration(
        color: isSolid ? bg : null,
        gradient: isSolid
            ? null
            : LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color.lerp(
                    bg,
                    Colors.white.withValues(alpha: bg.a),
                    t.isDark ? 0.08 : 0.26,
                  )!,
                  bg,
                ],
              ),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(borderRadius),
          side: (isSolid || highContrast)
              ? BorderSide(
                  color: accent.withValues(
                    alpha: highContrast ? 0.62 : (t.isDark ? 0.34 : 0.22),
                  ),
                  width: highContrast ? 1.15 : 0.75,
                )
              : BorderSide.none,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              GrassBagSquircleIcon(
                icon: icon ?? defaultIcon,
                color: accent,
                size: 28,
                iconSize: 14.5,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (title != null && title!.isNotEmpty)
                      Text(
                        title!,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -0.15,
                          color: t.text,
                        ),
                      ),
                    if (message.isNotEmpty) ...[
                      if (title != null && title!.isNotEmpty) const SizedBox(height: 2.5),
                      Text(
                        message,
                        style: TextStyle(
                          fontSize: 12.2,
                          height: 1.44,
                          color: (title != null && title!.isNotEmpty) ? t.text2 : t.text,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: 10),
                trailing!,
              ],
            ],
          ),
          if (action != null) ...[
            const SizedBox(height: 10),
            action!,
          ],
        ],
      ),
    );

    return bannerBox;
  }
}

/// Canonical stadium filter/selection chip with spring haptics and consistent contrast
/// across all 6 OKLCH light & dark accents (including Graphite & Amber!).
class GrassBagFilterChip extends StatelessWidget {
  const GrassBagFilterChip({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
    this.icon,
    this.showDot = false,
    this.dotColor,
    this.padding = const EdgeInsets.symmetric(horizontal: 12, vertical: 6.5),
    this.fontSize = 12,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final IconData? icon;
  final bool showDot;
  final Color? dotColor;
  final EdgeInsetsGeometry padding;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final fg = selected ? t.onPrimary : t.text2;
    final animDur = GrassBagMotion.duration(context, const Duration(milliseconds: 170));
    final chipContent = Padding(
      padding: padding,
      child: AnimatedSize(
        duration: animDur,
        curve: Curves.easeOutCubic,
        alignment: Alignment.centerLeft,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (icon != null) ...[
              TweenAnimationBuilder<Color?>(
                duration: animDur,
                curve: Curves.easeOutCubic,
                tween: ColorTween(end: fg),
                builder: (_, col, __) => Icon(icon, size: fontSize + 1.5, color: col ?? fg),
              ),
              const SizedBox(width: 5),
            ],
            Flexible(
              child: AnimatedDefaultTextStyle(
                duration: animDur,
                curve: Curves.easeOutCubic,
                style: TextStyle(
                  fontSize: fontSize,
                  fontFamily: Theme.of(context).textTheme.labelMedium?.fontFamily,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: fg,
                ),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            if (showDot) ...[
              const SizedBox(width: 5),
              AnimatedContainer(
                duration: animDur,
                curve: Curves.easeOutCubic,
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: selected ? t.onPrimary.withValues(alpha: 0.92) : (dotColor ?? t.warn),
                  shape: BoxShape.circle,
                ),
              ),
            ],
          ],
        ),
      ),
    );
    final highContrast = MediaQuery.highContrastOf(context);
    final unselectedFill = t.isDark
        ? Colors.white.withValues(alpha: isSolid ? 0.095 : 0.082)
        : (isSolid ? const Color(0x11162E42) : const Color(0x0F122436));
    // Keep CustomPaint permanently mounted (toggling only `foregroundPainter`) AND layer
    // the active `t.primary` fill with constant RGB over the resting well so toggling
    // `selected` NEVER unmounts `_AnimatedContainerState` or lerps through gray!
    final pillBody = CustomPaint(
      foregroundPainter: (!isSolid && !highContrast && !selected)
          ? GrassBagFresnelRimPainter(
              isDark: t.isDark,
              isPill: true,
              innerWell: true,
              frosted: ambientTier == GrassBagGlassTier.frosted,
              accent: t.primaryHi,
              paintTopSheen: false,
            )
          : null,
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: unselectedFill,
          shape: const StadiumBorder(),
        ),
        child: AnimatedContainer(
          duration: animDur,
          curve: Curves.easeOutCubic,
          decoration: ShapeDecoration(
            color: t.primary.withValues(alpha: selected ? 1.0 : 0.0),
            shape: StadiumBorder(
              side: (isSolid || highContrast)
                  ? BorderSide(
                      color: selected ? t.primary : (highContrast ? t.sepStrong : t.sep),
                      width: highContrast ? 1.1 : 0.65,
                    )
                  : BorderSide.none,
            ),
          ),
          child: chipContent,
        ),
      ),
    );
    return GrassBagSpringTap(
      onTap: onTap,
      pressedScale: 0.94,
      haptic: true,
      enablePointerGlow: false,
      child: pillBody,
    );
  }
}

// ---------------------------------------------------------------------------
// Apple iOS 26/27 Floating Liquid Glass Context Menus, Press-Hold Scrubbing & Text Selection Toolbars
// ---------------------------------------------------------------------------

/// Miniature 4-bar Apple-style reasoning depth indicator used inside the composer
/// effort badge and the iOS Liquid Glass long-press thinking-effort menu.
class GrassBagEffortDepthBars extends StatelessWidget {
  const GrassBagEffortDepthBars({
    super.key,
    required this.level,
    required this.activeColor,
    this.inactiveColor,
    this.compact = false,
  });

  /// Normalized depth level in `0..4`.
  final int level;
  final Color activeColor;
  final Color? inactiveColor;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final clamped = level.clamp(0, 4);
    final offColor = inactiveColor ?? activeColor.withValues(alpha: 0.20);
    final heights = compact
        ? const [4.0, 6.2, 8.4, 10.6]
        : const [5.0, 7.8, 10.6, 13.4];
    final barW = compact ? 2.0 : 2.5;
    final gap = compact ? 1.5 : 2.0;

    return Row(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        for (var i = 0; i < 4; i++) ...[
          if (i > 0) SizedBox(width: gap),
          AnimatedContainer(
            duration: GrassBagMotion.duration(context, const Duration(milliseconds: 180)),
            curve: Curves.easeOutCubic,
            width: barW,
            height: heights[i],
            decoration: BoxDecoration(
              color: i < clamped ? activeColor : offColor,
              borderRadius: BorderRadius.circular(barW),
            ),
          ),
        ],
      ],
    );
  }
}

/// Compact horizontal quick-action tile rendered at the top of an iOS 26/27
/// Liquid Glass context menu (matching iOS Safari / Mail / Notes quick icon strip).
class GrassBagContextMenuQuickAction {
  const GrassBagContextMenuQuickAction({
    required this.label,
    required this.icon,
    required this.onTap,
    this.selected = false,
    this.destructive = false,
    this.accentColor,
    this.enabled = true,
  });

  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final bool selected;
  final bool destructive;
  final Color? accentColor;
  final bool enabled;
}

/// Single item inside [showGrassBagGlassContextMenu].
class GrassBagContextMenuItem {
  const GrassBagContextMenuItem({
    required this.label,
    required this.icon,
    required this.onTap,
    this.subtitle,
    this.destructive = false,
    this.selected = false,
    this.dividerBefore = false,
    this.accentColor,
    this.trailing,
    this.badge,
    this.enabled = true,
  });

  final String label;
  final IconData icon;
  final VoidCallback onTap;
  final String? subtitle;
  final bool destructive;
  final bool selected;
  final bool dividerBefore;
  final Color? accentColor;
  final Widget? trailing;
  final String? badge;
  final bool enabled;
}

/// Menu content specification returned dynamically by [GrassBagGlassLongPressTrigger].
class GrassBagLongPressMenuSpec {
  const GrassBagLongPressMenuSpec({
    required this.items,
    this.quickActions = const [],
    this.headerTitle,
    this.headerSubtitle,
    this.menuWidth,
    this.preferAbove,
  });

  final List<GrassBagContextMenuItem> items;
  final List<GrassBagContextMenuQuickAction> quickActions;
  final String? headerTitle;
  final String? headerSubtitle;
  final double? menuWidth;
  final bool? preferAbove;
}

/// Native iOS 27 / UiUi `MorphAnimationSettings` eject spring curve for blooming Liquid Glass menus.
class _GrassBagSpringBloomCurve extends Curve {
  const _GrassBagSpringBloomCurve();

  @override
  double transformInternal(double t) => UiUiGlassSprings.morphEjectCurve.transform(t);
}

/// Wraps any floating pill, orb, or chrome button with authentic Apple iOS 26/27
/// **press-hold anticipation lift + Liquid Glass menu bloom + continuous single-gesture
/// slide-to-select scrubbing** (plus desktop right-click parity).
///
/// - **Quick tap** (`< holdDuration`): zero delay, child's own `onTap` wins immediately.
/// - **Touch & hold** (`105ms → holdDuration`): subtle elastic swell (`1.0 → 1.055`) & specular
///   accent halo telegraphing the imminent Liquid Glass pop.
/// - **Commit** (`holdDuration`): `LongPressGestureRecognizer` wins the arena (automatically
///   cancelling child `onTap` so release never triggers a stray tap!), fires `mediumImpact()`,
///   lifts the trigger spotlight above a whisper-clean scrim, and blooms the anchored Liquid
///   Glass menu.
/// - **Single-gesture scrub**: keeping the thumb down and gliding onto any quick-action tile
///   or row glides a translucent Liquid Glass highlight capsule smoothly underneath with
///   `selectionClick()` haptics; lifting the thumb activates that option immediately!
/// - **Hold & lift**: releasing on the trigger keeps the menu gracefully open for tapping.
class GrassBagGlassLongPressTrigger extends StatefulWidget {
  const GrassBagGlassLongPressTrigger({
    super.key,
    required this.child,
    required this.tier,
    required this.menuBuilder,
    this.liftedBuilder,
    this.onWillOpen,
    this.enabled = true,
    this.enableSecondaryClick = true,
    this.holdDuration = const Duration(milliseconds: 350),
    this.anticipationBorderRadius = 18.0,
    this.isCircle = false,
  });

  final Widget child;
  final GrassBagGlassTier tier;
  final GrassBagLongPressMenuSpec? Function(BuildContext context) menuBuilder;
  final Widget Function(BuildContext context)? liftedBuilder;
  final VoidCallback? onWillOpen;
  final bool enabled;
  final bool enableSecondaryClick;
  final Duration holdDuration;
  final double anticipationBorderRadius;
  final bool isCircle;

  @override
  State<GrassBagGlassLongPressTrigger> createState() =>
      _GrassBagGlassLongPressTriggerState();
}

class _GrassBagGlassLongPressTriggerState
    extends State<GrassBagGlassLongPressTrigger>
    with SingleTickerProviderStateMixin {
  SingleSpringController? _chargeSpring;
  final _SpringTickProxy _tickProxy = _SpringTickProxy();
  Timer? _chargeTimer;
  int? _activePointerId;
  Offset _downGlobalPos = Offset.zero;
  bool _charging = false;
  bool _menuOpen = false;
  bool _disposed = false;
  final ValueNotifier<bool> _chargeOrOpenNotifier = ValueNotifier<bool>(false);
  GlobalKey<_GrassBagGlassContextMenuViewState>? _activeMenuKey;

  void _syncChargeOrOpen() {
    if (_disposed) return;
    // Only cancel descendant tap-press springs once hold charge has genuinely engaged or the
    // menu is open, so normal 80–120ms short taps keep their full spring-tap responsiveness.
    final active = _charging || _menuOpen;
    if (_chargeOrOpenNotifier.value != active) {
      _chargeOrOpenNotifier.value = active;
    }
  }

  void _ensureChargeSpring() {
    if (_chargeSpring != null) return;
    _chargeSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.smooth(duration: const Duration(milliseconds: 220)),
      initialValue: 0.0,
    )..addListener(_tickProxy.notify);
  }

  void _cancelCharge({bool snap = false}) {
    _chargeTimer?.cancel();
    _chargeTimer = null;
    final wasCharging = _charging;
    _charging = false;
    _syncChargeOrOpen();
    final spring = _chargeSpring;
    if (spring != null && (wasCharging || spring.value.abs() > 0.001)) {
      if (snap || !mounted || MediaQuery.disableAnimationsOf(context)) {
        spring.setValue(0.0);
      } else {
        spring.spring = GlassSpring.snappy(duration: const Duration(milliseconds: 190));
        spring.animateTo(0.0);
      }
    }
  }

  void _startChargeTimer({required bool inScrollable}) {
    _chargeTimer?.cancel();
    // Defer anticipation inside scrollable lists (135ms) so vertical thumb scrolling never
    // flashes list rows, and wait 105ms on fixed chrome so crisp short taps never fight charge.
    final baseDelay = inScrollable ? 135 : 105;
    final delayMs = math.min(baseDelay, math.max(60, widget.holdDuration.inMilliseconds ~/ 3));
    _chargeTimer = Timer(Duration(milliseconds: delayMs), () {
      if (!mounted || _activePointerId == null || _menuOpen) return;
      if (MediaQuery.disableAnimationsOf(context)) return;
      _charging = true;
      _syncChargeOrOpen();
      _ensureChargeSpring();
      _chargeSpring!.spring = GlassSpring.smooth(
        duration: Duration(
          milliseconds: math.max(120, widget.holdDuration.inMilliseconds - delayMs),
        ),
      );
      _chargeSpring!.animateTo(1.0);
    });
  }

  void _openMenu({
    required Offset fingerGlobalPos,
    required bool interactiveScrub,
  }) {
    if (!widget.enabled || _menuOpen || !mounted) return;
    final spec = widget.menuBuilder(context);
    if (spec == null || (spec.items.isEmpty && spec.quickActions.isEmpty)) {
      _cancelCharge();
      return;
    }
    final renderBox = context.findRenderObject();
    if (renderBox is! RenderBox || !renderBox.hasSize || !renderBox.attached) {
      _cancelCharge();
      return;
    }
    // Run `onWillOpen` BEFORE measuring so closing transient popovers (`_plusOpen`, etc.)
    // starts immediately and is tracked live across subsequent layout frames!
    widget.onWillOpen?.call();

    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    final overlayBox = overlay?.context.findRenderObject() as RenderBox?;
    final ancestorScrollPos = Scrollable.maybeOf(context)?.position;
    Rect? measureTargetInOverlay() {
      if (!mounted) return null;
      final box = context.findRenderObject();
      if (box is! RenderBox || !box.hasSize || !box.attached) return null;
      final oBox = overlay?.context.findRenderObject();
      if (oBox is RenderBox && oBox.hasSize && oBox.attached) {
        final tl = box.localToGlobal(Offset.zero, ancestor: oBox);
        final br = box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: oBox);
        return Rect.fromPoints(tl, br);
      }
      return box.localToGlobal(Offset.zero) & box.size;
    }

    final targetRect = measureTargetInOverlay() ?? (renderBox.localToGlobal(Offset.zero) & renderBox.size);
    final fingerInOverlay = (overlayBox != null && overlayBox.hasSize && overlayBox.attached)
        ? overlayBox.globalToLocal(fingerGlobalPos)
        : fingerGlobalPos;
    final pointerId = interactiveScrub ? _activePointerId : null;
    _chargeTimer?.cancel();
    _chargeTimer = null;
    _charging = false;
    final spring = _chargeSpring;
    if (spring != null) {
      if (MediaQuery.disableAnimationsOf(context)) {
        spring.setValue(0.0);
      } else {
        // Settle smoothly back to resting scale while keeping `_menuOpen` active state in place!
        spring.spring = GlassSpring.snappy(duration: const Duration(milliseconds: 180));
        spring.animateTo(0.0);
      }
    }

    final menuKey = GlobalKey<_GrassBagGlassContextMenuViewState>();
    _activeMenuKey = menuKey;
    setState(() {
      _menuOpen = true;
      _syncChargeOrOpen();
    });

    _showGrassBagGlassContextMenuInternal(
      context,
      tier: widget.tier,
      items: spec.items,
      quickActions: spec.quickActions,
      headerTitle: spec.headerTitle,
      headerSubtitle: spec.headerSubtitle,
      menuWidth: spec.menuWidth,
      preferAbove: spec.preferAbove,
      targetRect: targetRect,
      resolveTargetRect: measureTargetInOverlay,
      ancestorScrollPosition: ancestorScrollPos,
      globalAnchor: targetRect.center,
      interactiveScrub: interactiveScrub,
      scrubPointerId: pointerId,
      initialFingerPosition: fingerInOverlay,
      coordinatesInOverlay: true,
      viewKey: menuKey,
    ).whenComplete(() {
      if (_activeMenuKey == menuKey) {
        _activeMenuKey = null;
      }
      _activePointerId = null;
      if (mounted && _menuOpen) {
        setState(() {
          _menuOpen = false;
          _syncChargeOrOpen();
        });
      } else {
        _menuOpen = false;
        _syncChargeOrOpen();
      }
      _cancelCharge();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _chargeTimer?.cancel();
    _chargeSpring?.removeListener(_tickProxy.notify);
    _chargeSpring?.dispose();
    _chargeOrOpenNotifier.dispose();
    _tickProxy.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    final inScrollable = Scrollable.maybeOf(context) != null;

    // Native iOS 26 `UIMenu` in-place trigger architecture:
    // - NEVER hides the real widget (`NO Visibility(visible: false)`) and NEVER clones a fake
    //   widget into the root Overlay — preserving 100% exact pixel alignment, parent scroll clip,
    //   loose/intrinsic constraints, and shared `GrassBagGlassBarLayer` / `composer-pill` optics!
    // - Smooth Liquid Glass tactile swell (`+4.2%` on circle buttons, `+2.4%` on pills/rows)
    //   matching `GlassButton`'s native swell direction without double-twitching against tap shrink,
    //   settling cleanly to a subtle lifted state while `_menuOpen` is active.
    final animatedChild = _GrassBagLongPressChargeScope(
      notifier: _chargeOrOpenNotifier,
      child: ListenableBuilder(
        listenable: Listenable.merge([_tickProxy, _chargeOrOpenNotifier]),
        child: widget.child,
        builder: (context, child) {
          final c = (_chargeSpring?.value ?? 0.0).clamp(0.0, 1.15);
          final openLift = _menuOpen && !GrassBagMotion.reduceMotion(context)
              ? (widget.isCircle ? 0.022 : 0.012)
              : 0.0;
          final swellDelta = widget.isCircle ? 0.042 : 0.024;
          final scale = 1.0 + math.max(openLift, swellDelta * c);
          final active = (scale - 1.0).abs() >= 0.001;
          return LiquidGlassSelfScaleScope(
            selfScaled: LiquidGlassSelfScaleScope.of(context) ||
                (active && scale < LiquidGlassSelfScaleScope.freezeScaleThreshold),
            child: Transform(
              alignment: Alignment.center,
              transform: active
                  ? (Matrix4.identity()..scaleByDouble(scale, scale, 1.0, 1.0))
                  : Matrix4.identity(),
              child: child!,
            ),
          );
        },
      ),
    );

    final gestures = <Type, GestureRecognizerFactory>{
      LongPressGestureRecognizer:
          GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
        () => LongPressGestureRecognizer(
          duration: widget.holdDuration,
          debugOwner: this,
        ),
        (instance) {
          instance
            ..onLongPressStart = (details) {
              _openMenu(
                fingerGlobalPos: details.globalPosition,
                interactiveScrub: true,
              );
            }
            ..onLongPressMoveUpdate = (details) {
              _activeMenuKey?.currentState?.handleFallbackScrubMove(
                details.globalPosition,
              );
            }
            ..onLongPressEnd = (details) {
              _activeMenuKey?.currentState?.handleFallbackScrubEnd(
                details.globalPosition,
              );
            }
            ..onLongPressCancel = () {
              _cancelCharge();
            };
        },
      ),
      if (widget.enableSecondaryClick)
        TapGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
          () => TapGestureRecognizer(debugOwner: this),
          (instance) {
            instance.onSecondaryTapDown = (details) {
              _openMenu(
                fingerGlobalPos: details.globalPosition,
                interactiveScrub: false,
              );
            };
          },
        ),
    };

    final moveSlop = inScrollable ? 10.0 : 18.0;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        // Support macOS system-wide Control + Primary Click as instant secondary-click menu!
        if (widget.enableSecondaryClick &&
            GrassBagAppleNativeUi.isMacOs &&
            e.kind == PointerDeviceKind.mouse &&
            (e.buttons & kPrimaryMouseButton) != 0 &&
            HardwareKeyboard.instance.isControlPressed) {
          _openMenu(
            fingerGlobalPos: e.position,
            interactiveScrub: false,
          );
          return;
        }
        // Only track primary touch / primary mouse button for press-hold anticipation.
        if (e.kind == PointerDeviceKind.mouse &&
            (e.buttons & kPrimaryMouseButton) == 0) {
          return;
        }
        if (_activePointerId != null || _menuOpen) return;
        _activePointerId = e.pointer;
        _downGlobalPos = e.position;
        _startChargeTimer(inScrollable: inScrollable);
      },
      onPointerMove: (e) {
        if (_activePointerId != e.pointer || _menuOpen) return;
        if ((e.position - _downGlobalPos).distance > moveSlop) {
          _cancelCharge();
        }
      },
      onPointerUp: (e) {
        if (_activePointerId == e.pointer) {
          if (!_menuOpen) {
            _activePointerId = null;
          }
          _cancelCharge();
        }
      },
      onPointerCancel: (e) {
        if (_activePointerId == e.pointer) {
          if (!_menuOpen) {
            _activePointerId = null;
          }
          _cancelCharge();
        }
      },
      child: RawGestureDetector(
        behavior: HitTestBehavior.translucent,
        gestures: gestures,
        child: animatedChild,
      ),
    );
  }
}

/// Anchored Apple iOS 26/27 floating Liquid Glass popup context menu with:
/// - Underdamped iOS 27 spring bloom from the trigger's exact bounding rect
/// - Continuous translucent sliding Liquid Glass selection lens (`AnimatedPositioned`)
/// - Optional compact top horizontal [quickActions] strip
/// - Optional lifted trigger spotlight floating cleanly above a whisper-light scrim
/// - Single-gesture press-hold-slide-release scrubbing + desktop hover & right-click parity
Future<void> showGrassBagGlassContextMenu(
  BuildContext context, {
  required List<GrassBagContextMenuItem> items,
  required GrassBagGlassTier tier,
  List<GrassBagContextMenuQuickAction> quickActions = const [],
  Offset? globalAnchor,
  Rect? targetRect,
  String? headerTitle,
  String? headerSubtitle,
  double? menuWidth,
  bool? preferAbove,
  Widget Function(BuildContext context)? liftedTriggerBuilder,
}) =>
    _showGrassBagGlassContextMenuInternal(
      context,
      items: items,
      tier: tier,
      quickActions: quickActions,
      globalAnchor: globalAnchor,
      targetRect: targetRect,
      headerTitle: headerTitle,
      headerSubtitle: headerSubtitle,
      menuWidth: menuWidth,
      preferAbove: preferAbove,
      liftedTriggerBuilder: liftedTriggerBuilder,
    );

VoidCallback? _activeGlassContextMenuClose;

/// True while an iOS-style [showGrassBagGlassContextMenu] overlay is currently mounted.
/// Allows underlying text fields to keep focus (zero soft-keyboard collapse on mobile!)
/// while ignoring hardware send/navigation shortcuts behind the open menu.
bool get isGrassBagContextMenuOpen => _activeGlassContextMenuClose != null;

/// Dismisses any currently mounted [showGrassBagGlassContextMenu] overlay.
bool dismissActiveGrassBagContextMenu() {
  final close = _activeGlassContextMenuClose;
  if (close == null) return false;
  close();
  return true;
}

Future<void> _showGrassBagGlassContextMenuInternal(
  BuildContext context, {
  required List<GrassBagContextMenuItem> items,
  required List<GrassBagContextMenuQuickAction> quickActions,
  required GrassBagGlassTier tier,
  Offset? globalAnchor,
  Rect? targetRect,
  Rect? Function()? resolveTargetRect,
  Listenable? ancestorScrollPosition,
  String? headerTitle,
  String? headerSubtitle,
  double? menuWidth,
  bool? preferAbove,
  Widget Function(BuildContext context)? liftedTriggerBuilder,
  bool interactiveScrub = false,
  int? scrubPointerId,
  Offset? initialFingerPosition,
  bool coordinatesInOverlay = false,
  GlobalKey<_GrassBagGlassContextMenuViewState>? viewKey,
}) async {
  if (items.isEmpty && quickActions.isEmpty) return;

  // Dual-Track Apple Native Menus: on live iOS, iPadOS (`UIMenu`) and macOS (`NSMenu`),
  // present genuine OS-native menus with SF Symbols, inline quick actions, checkmarks,
  // and destructive styling while preserving our replicated Kyant Liquid Glass menu on Android!
  if (GrassBagAppleNativeUi.shouldUseNativeControls(context)) {
    _activeGlassContextMenuClose?.call();
    GrassBagHaptics.boundary();
    final actionCallbacks = <String, VoidCallback>{};
    final serializedQuick = <Map<String, dynamic>>[];
    for (var i = 0; i < quickActions.length; i++) {
      final qa = quickActions[i];
      if (!qa.enabled) continue;
      final id = 'qa_$i';
      actionCallbacks[id] = qa.onTap;
      final sym = GrassBagAppleNativeUi.cupertinoIconToSfSymbol(qa.icon);
      serializedQuick.add(<String, dynamic>{
        'id': id,
        'label': qa.label,
        'isDestructive': qa.destructive,
        if (sym != null) 'sfSymbol': sym,
      });
    }
    final serializedItems = <Map<String, dynamic>>[];
    for (var i = 0; i < items.length; i++) {
      final it = items[i];
      final id = 'item_$i';
      if (it.enabled) {
        actionCallbacks[id] = it.onTap;
      }
      final sym = GrassBagAppleNativeUi.cupertinoIconToSfSymbol(it.icon);
      final badgeSuffix = (it.badge != null && it.badge!.trim().isNotEmpty)
          ? ' (${it.badge!.trim()})'
          : '';
      serializedItems.add(<String, dynamic>{
        'id': id,
        'label': '${it.label}$badgeSuffix',
        if (it.subtitle != null && it.subtitle!.trim().isNotEmpty)
          'subtitle': it.subtitle!.trim(),
        'isDestructive': it.destructive,
        'isSelected': it.selected,
        'enabled': it.enabled,
        'showDividerBefore': it.dividerBefore,
        if (sym != null) 'sfSymbol': sym,
      });
    }
    final resolvedRect = targetRect ?? resolveTargetRect?.call();
    final anchor = globalAnchor ?? initialFingerPosition ?? resolvedRect?.center;
    final selectedId = await GrassBagNativeBridge.instance.showAppleNativeContextMenu(<String, dynamic>{
      'items': serializedItems,
      'quickActions': serializedQuick,
      if (headerTitle != null && headerTitle.trim().isNotEmpty) 'headerTitle': headerTitle.trim(),
      if (headerSubtitle != null && headerSubtitle.trim().isNotEmpty)
        'headerSubtitle': headerSubtitle.trim(),
      if (preferAbove != null) 'preferAbove': preferAbove,
      if (anchor != null) ...{
        'anchorX': anchor.dx,
        'anchorY': anchor.dy,
      },
      if (resolvedRect != null) ...{
        'targetX': resolvedRect.left,
        'targetY': resolvedRect.top,
        'targetW': resolvedRect.width,
        'targetH': resolvedRect.height,
      },
    });
    if (selectedId != null) {
      actionCallbacks[selectedId]?.call();
    }
    return;
  }

  final overlay = Overlay.maybeOf(context, rootOverlay: true);
  if (overlay == null) return;
  _activeGlassContextMenuClose?.call();
  final reduceMotion = GrassBagMotion.reduceMotion(context);
  final overlayBox = overlay.context.findRenderObject();
  Rect? resolvedInitialRect = targetRect;
  Offset? resolvedAnchor = globalAnchor;
  Offset? resolvedFinger = initialFingerPosition;
  if (!coordinatesInOverlay && overlayBox is RenderBox && overlayBox.hasSize && overlayBox.attached) {
    if (resolvedInitialRect != null) {
      resolvedInitialRect = Rect.fromPoints(
        overlayBox.globalToLocal(resolvedInitialRect.topLeft),
        overlayBox.globalToLocal(resolvedInitialRect.bottomRight),
      );
    }
    if (resolvedAnchor != null) {
      resolvedAnchor = overlayBox.globalToLocal(resolvedAnchor);
    }
    if (resolvedFinger != null) {
      resolvedFinger = overlayBox.globalToLocal(resolvedFinger);
    }
  }
  GrassBagHaptics.boundary();
  final capturedThemes = InheritedTheme.capture(
    from: context,
    to: overlay.context,
  );
  final completer = Completer<void>();
  var removed = false;
  late final OverlayEntry entry;

  void finishCompleter() {
    if (!completer.isCompleted) {
      completer.complete();
    }
  }

  void removeEntry() {
    if (removed) return;
    removed = true;
    if (_activeGlassContextMenuClose == removeEntry) {
      _activeGlassContextMenuClose = null;
    }
    if (entry.mounted) {
      entry.remove();
    }
    finishCompleter();
  }

  void handleViewDisposed() {
    removed = true;
    if (_activeGlassContextMenuClose == removeEntry) {
      _activeGlassContextMenuClose = null;
    }
    finishCompleter();
  }

  // Hosted directly in the root Overlay (instead of Navigator.push) so active
  // touch pointers are NEVER cancelled by NavigatorState._cancelActivePointers()
  // — enabling true native iOS 26/27 continuous press-hold-slide-release scrubbing!
  entry = OverlayEntry(
    builder: (overlayContext) => capturedThemes.wrap(
      _GrassBagGlassContextMenuView(
        key: viewKey,
        items: items,
        quickActions: quickActions,
        tier: tier,
        reduceMotion: reduceMotion,
        globalAnchor: resolvedAnchor,
        targetRect: resolvedInitialRect,
        resolveTargetRect: resolveTargetRect,
        ancestorScrollPosition: ancestorScrollPosition,
        headerTitle: headerTitle,
        headerSubtitle: headerSubtitle,
        menuWidth: menuWidth,
        preferAbove: preferAbove,
        interactiveScrub: interactiveScrub,
        scrubPointerId: scrubPointerId,
        initialFingerPosition: resolvedFinger,
        onRequestRemove: removeEntry,
        onDisposed: handleViewDisposed,
      ),
    ),
  );
  _activeGlassContextMenuClose = removeEntry;
  overlay.insert(entry);
  return completer.future;
}

class _GrassBagGlassContextMenuView extends StatefulWidget {
  const _GrassBagGlassContextMenuView({
    super.key,
    required this.items,
    required this.quickActions,
    required this.tier,
    required this.reduceMotion,
    required this.onRequestRemove,
    required this.onDisposed,
    this.globalAnchor,
    this.targetRect,
    this.resolveTargetRect,
    this.ancestorScrollPosition,
    this.headerTitle,
    this.headerSubtitle,
    this.menuWidth,
    this.preferAbove,
    this.interactiveScrub = false,
    this.scrubPointerId,
    this.initialFingerPosition,
  });

  final List<GrassBagContextMenuItem> items;
  final List<GrassBagContextMenuQuickAction> quickActions;
  final GrassBagGlassTier tier;
  final bool reduceMotion;
  final VoidCallback onRequestRemove;
  final VoidCallback onDisposed;
  final Offset? globalAnchor;
  final Rect? targetRect;
  final Rect? Function()? resolveTargetRect;
  final Listenable? ancestorScrollPosition;
  final String? headerTitle;
  final String? headerSubtitle;
  final double? menuWidth;
  final bool? preferAbove;
  final bool interactiveScrub;
  final int? scrubPointerId;
  final Offset? initialFingerPosition;

  @override
  State<_GrassBagGlassContextMenuView> createState() =>
      _GrassBagGlassContextMenuViewState();
}

class _GrassBagGlassContextMenuViewState
    extends State<_GrassBagGlassContextMenuView>
    with TickerProviderStateMixin, WidgetsBindingObserver {
  static const Curve _bloomCurve = _GrassBagSpringBloomCurve();
  static const double _menuInnerRadius = 16.0; // Concentric: 22pt platter - 6pt inset
  static const double _scrubArmDistance = 14.0;
  static const double _scrubHorizontalCorridor = 48.0;

  late final SingleSpringController _rowTopSpring;
  late final SingleSpringController _rowHeightSpring;
  late final SingleSpringController _quickLeftSpring;
  late final SingleSpringController _quickWidthSpring;
  final ScrollController _menuScrollCtrl = ScrollController();
  final GlobalKey _platterBoxKey = GlobalKey();
  final GlobalKey _scrollViewportKey = GlobalKey();
  bool _rowLensPositioned = false;
  bool _quickLensPositioned = false;
  Rect? _liveTargetRect;

  late final List<GlobalKey> _quickKeys;
  late final List<GlobalKey> _rowKeys;
  final GlobalKey _quickStripKey = GlobalKey();
  final GlobalKey _listStackKey = GlobalKey();

  bool _scrubActive = false;
  int? _scrubPointerId;
  late final bool _usingPointerRouter;
  late Offset _initialFingerPos;
  bool _scrubArmed = false;
  bool _leftTriggerRect = false;
  bool _didPop = false;

  int? _hoveredQuickIndex;
  Rect? _hoveredQuickRect;
  int? _hoveredRowIndex;
  Rect? _hoveredRowRect;

  late final AnimationController _controller;
  late CurvedAnimation _scrimCurve;

  void _refreshLiveTargetRect() {
    if (!mounted || _didPop) return;
    final refreshed = widget.resolveTargetRect?.call();
    if (refreshed == null) return;
    final prev = _liveTargetRect;
    if (prev == null ||
        (refreshed.topLeft - prev.topLeft).distance > 0.4 ||
        (refreshed.bottomRight - prev.bottomRight).distance > 0.4) {
      setState(() => _liveTargetRect = refreshed);
    }
  }

  @override
  void initState() {
    super.initState();
    _quickKeys = List<GlobalKey>.generate(widget.quickActions.length, (_) => GlobalKey());
    _rowKeys = List<GlobalKey>.generate(widget.items.length, (_) => GlobalKey());
    _scrubActive = widget.interactiveScrub || widget.scrubPointerId != null;
    _scrubPointerId = widget.scrubPointerId;
    _usingPointerRouter = _scrubActive;
    _liveTargetRect = widget.targetRect;
    _initialFingerPos = widget.initialFingerPosition ??
        widget.targetRect?.center ??
        widget.globalAnchor ??
        Offset.zero;
    _controller = AnimationController(
      vsync: this,
      duration: widget.reduceMotion
          ? const Duration(milliseconds: 80)
          : const Duration(milliseconds: 260),
      reverseDuration: widget.reduceMotion
          ? const Duration(milliseconds: 70)
          : const Duration(milliseconds: 175),
    );
    _rowTopSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.smooth(duration: const Duration(milliseconds: 120)),
      initialValue: 0.0,
    );
    _rowHeightSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.smooth(duration: const Duration(milliseconds: 120)),
      initialValue: 42.0,
    );
    _quickLeftSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.smooth(duration: const Duration(milliseconds: 120)),
      initialValue: 0.0,
    );
    _quickWidthSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.smooth(duration: const Duration(milliseconds: 120)),
      initialValue: 64.0,
    );
    _scrimCurve = CurvedAnimation(
      parent: _controller,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    _controller.forward();
    WidgetsBinding.instance.addPostFrameCallback((_) => _refreshLiveTargetRect());
    widget.ancestorScrollPosition?.addListener(_refreshLiveTargetRect);
    WidgetsBinding.instance.addObserver(this);
    HardwareKeyboard.instance.addHandler(_handleKeyEvent);
    if (_usingPointerRouter) {
      GestureBinding.instance.pointerRouter.addGlobalRoute(_handleGlobalPointer);
    }
  }

  @override
  void didChangeMetrics() {
    if (!mounted || _didPop) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _didPop) return;
      final refreshed = widget.resolveTargetRect?.call();
      if (refreshed != null && refreshed != _liveTargetRect) {
        setState(() => _liveTargetRect = refreshed);
      } else {
        setState(() {});
      }
    });
  }

  @override
  Future<bool> didPopRoute() async {
    if (!mounted || _didPop) return false;
    _dismiss();
    return true;
  }

  bool _handleKeyEvent(KeyEvent event) {
    if (!mounted || _didPop) return false;
    if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
      _dismiss();
      return true;
    }
    return false;
  }

  @override
  void dispose() {
    widget.ancestorScrollPosition?.removeListener(_refreshLiveTargetRect);
    WidgetsBinding.instance.removeObserver(this);
    HardwareKeyboard.instance.removeHandler(_handleKeyEvent);
    if (_usingPointerRouter) {
      GestureBinding.instance.pointerRouter.removeGlobalRoute(_handleGlobalPointer);
    }
    _controller.removeListener(_refreshLiveTargetRect);
    _scrimCurve.dispose();
    _controller.dispose();
    _menuScrollCtrl.dispose();
    _rowTopSpring.dispose();
    _rowHeightSpring.dispose();
    _quickLeftSpring.dispose();
    _quickWidthSpring.dispose();
    widget.onDisposed();
    super.dispose();
  }

  void _beginClose({VoidCallback? onAfterStart}) {
    if (_didPop) return;
    _didPop = true;
    _scrubActive = false;
    _scrubPointerId = null;
    if (mounted) {
      setState(() {});
    }
    onAfterStart?.call();
    _controller.reverse().whenComplete(() {
      widget.onRequestRemove();
    });
  }

  void _dismiss() {
    if (_didPop || !mounted) return;
    _beginClose();
  }

  void _activateRow(int index) {
    if (_didPop || index < 0 || index >= widget.items.length) return;
    final item = widget.items[index];
    if (!item.enabled) return;
    HapticFeedback.selectionClick();
    _beginClose(onAfterStart: item.onTap);
  }

  void _activateQuickAction(int index) {
    if (_didPop || index < 0 || index >= widget.quickActions.length) return;
    final qa = widget.quickActions[index];
    if (!qa.enabled) return;
    HapticFeedback.selectionClick();
    _beginClose(onAfterStart: qa.onTap);
  }

  Offset _globalToOverlayLocal(Offset globalPos) {
    final box = context.findRenderObject();
    if (box is RenderBox && box.hasSize && box.attached) {
      return box.globalToLocal(globalPos);
    }
    return globalPos;
  }

  Rect? _measurePlatterGlobalRect() {
    final box = _platterBoxKey.currentContext?.findRenderObject();
    if (box is RenderBox && box.hasSize && box.attached) {
      final p0 = box.localToGlobal(Offset.zero);
      final p1 = box.localToGlobal(box.size.bottomRight(Offset.zero));
      if ((p1.dx - p0.dx).abs() >= 4.0 && (p1.dy - p0.dy).abs() >= 4.0) {
        return Rect.fromPoints(p0, p1);
      }
    }
    return null;
  }

  bool _isInsidePlatterScrubCorridor(Offset globalPos, {double verticalMargin = 4.0}) {
    final platter = _measurePlatterGlobalRect();
    if (platter == null) return false;
    return Rect.fromLTRB(
      platter.left - _scrubHorizontalCorridor,
      platter.top - verticalMargin,
      platter.right + _scrubHorizontalCorridor,
      platter.bottom + verticalMargin,
    ).contains(globalPos);
  }

  bool _tryArmScrub(Offset overlayLocalPos, Offset globalPos) {
    if (_scrubArmed) return true;
    final moved = (overlayLocalPos - _initialFingerPos).distance;
    if (moved < _scrubArmDistance) {
      return false;
    }
    // Instant platter-entry arming: the moment the thumb slides >= 14dp into the menu platter's
    // vertical span (within a forgiving ±48dp curved-thumb corridor), arm single-motion scrub
    // immediately — even on tall triggers or fast flicks during the opening bloom!
    if (_isInsidePlatterScrubCorridor(globalPos, verticalMargin: 3.0)) {
      _leftTriggerRect = true;
      _scrubArmed = true;
      return true;
    }
    final trig = widget.resolveTargetRect?.call() ?? _liveTargetRect ?? widget.targetRect;
    if (trig != null && !_leftTriggerRect) {
      if (trig.inflate(3.0).contains(overlayLocalPos)) {
        // Thumb merely drifted horizontally inside a wide trigger pill -> keep unarmed!
        return false;
      }
      _leftTriggerRect = true;
    }
    if (moved < 20.0) {
      return false;
    }
    _scrubArmed = true;
    return true;
  }

  void _handleGlobalPointer(PointerEvent event) {
    if (!mounted || _didPop || !_scrubActive) return;
    if (event is PointerDownEvent) {
      // A new touch arrived after the menu opened -> normal tap mode, stop initial scrub!
      _scrubActive = false;
      _scrubPointerId = null;
      return;
    }
    _scrubPointerId ??= event.pointer;
    if (event.pointer != _scrubPointerId) return;
    final localPos = _globalToOverlayLocal(event.position);
    if (event is PointerMoveEvent) {
      if (_tryArmScrub(localPos, event.position)) {
        _updateScrubAt(event.position);
      }
    } else if (event is PointerUpEvent) {
      _scrubActive = false;
      _scrubPointerId = null;
      if (_scrubArmed) {
        _updateScrubAt(event.position);
        _commitScrubIfHovered();
      } else {
        _clearHover();
      }
    } else if (event is PointerCancelEvent) {
      _scrubActive = false;
      _scrubPointerId = null;
      _clearHover();
    }
  }

  void handleFallbackScrubMove(Offset globalPos) {
    if (!mounted || _didPop || _usingPointerRouter) return;
    final localPos = _globalToOverlayLocal(globalPos);
    if (_tryArmScrub(localPos, globalPos)) {
      _updateScrubAt(globalPos);
    }
  }

  void handleFallbackScrubEnd(Offset globalPos) {
    if (!mounted || _didPop || _usingPointerRouter) return;
    if (_scrubArmed) {
      _updateScrubAt(globalPos);
      _commitScrubIfHovered();
    } else {
      _clearHover();
    }
  }

  void _clearHover() {
    if (!mounted) return;
    if (_hoveredRowIndex != null || _hoveredQuickIndex != null) {
      setState(() {
        _hoveredRowIndex = null;
        _hoveredQuickIndex = null;
      });
    }
  }

  Rect? _measureRelativeRect(GlobalKey itemKey, GlobalKey containerKey) {
    final itemBox = itemKey.currentContext?.findRenderObject();
    final hostBox = containerKey.currentContext?.findRenderObject();
    if (itemBox is! RenderBox ||
        hostBox is! RenderBox ||
        !itemBox.hasSize ||
        !hostBox.hasSize ||
        !itemBox.attached ||
        !hostBox.attached) {
      return null;
    }
    final topLeft = itemBox.localToGlobal(Offset.zero, ancestor: hostBox);
    return topLeft & itemBox.size;
  }

  void _setHoveredRow(int? index, {bool withHaptic = false}) {
    if (!mounted) return;
    if (index == null) {
      if (_hoveredRowIndex != null) {
        setState(() => _hoveredRowIndex = null);
      }
      return;
    }
    if (index < 0 || index >= widget.items.length || !widget.items[index].enabled) {
      return;
    }
    final rect = _measureRelativeRect(_rowKeys[index], _listStackKey);
    final changed = _hoveredRowIndex != index || _hoveredQuickIndex != null;
    if (rect != null) {
      final snap = !_rowLensPositioned || GrassBagMotion.reduceMotion(context);
      if (snap) {
        _rowTopSpring.setValue(rect.top);
        _rowHeightSpring.setValue(rect.height);
      } else {
        _rowTopSpring.animateTo(rect.top);
        _rowHeightSpring.animateTo(rect.height);
      }
      _rowLensPositioned = true;
    }
    setState(() {
      _hoveredQuickIndex = null;
      _hoveredRowIndex = index;
      if (rect != null) _hoveredRowRect = rect;
    });
    if (changed && withHaptic) {
      GrassBagHaptics.selection();
    }
  }

  void _setHoveredQuick(int? index, {bool withHaptic = false}) {
    if (!mounted) return;
    if (index == null) {
      if (_hoveredQuickIndex != null) {
        setState(() => _hoveredQuickIndex = null);
      }
      return;
    }
    if (index < 0 ||
        index >= widget.quickActions.length ||
        !widget.quickActions[index].enabled) {
      return;
    }
    final rect = _measureRelativeRect(_quickKeys[index], _quickStripKey);
    final changed = _hoveredQuickIndex != index || _hoveredRowIndex != null;
    if (rect != null) {
      final snap = !_quickLensPositioned || GrassBagMotion.reduceMotion(context);
      if (snap) {
        _quickLeftSpring.setValue(rect.left);
        _quickWidthSpring.setValue(rect.width);
      } else {
        _quickLeftSpring.animateTo(rect.left);
        _quickWidthSpring.animateTo(rect.width);
      }
      _quickLensPositioned = true;
    }
    setState(() {
      _hoveredRowIndex = null;
      _hoveredQuickIndex = index;
      if (rect != null) _hoveredQuickRect = rect;
    });
    if (changed && withHaptic) {
      GrassBagHaptics.selection();
    }
  }

  void _updateScrubAt(Offset globalPos) {
    if (!_scrubArmed) return;
    if (_menuScrollCtrl.hasClients) {
      final scrollBox = _scrollViewportKey.currentContext?.findRenderObject();
      if (scrollBox is RenderBox && scrollBox.hasSize && scrollBox.attached) {
        final vpTop = scrollBox.localToGlobal(Offset.zero).dy;
        final vpBottom = vpTop + scrollBox.size.height;
        final maxExt = _menuScrollCtrl.position.maxScrollExtent;
        if (maxExt > 0) {
          if (globalPos.dy >= vpTop - 16 && globalPos.dy < vpTop + 26) {
            final next = (_menuScrollCtrl.offset - 8.5).clamp(0.0, maxExt);
            if (next != _menuScrollCtrl.offset) _menuScrollCtrl.jumpTo(next);
          } else if (globalPos.dy > vpBottom - 26 && globalPos.dy <= vpBottom + 16) {
            final next = (_menuScrollCtrl.offset + 8.5).clamp(0.0, maxExt);
            if (next != _menuScrollCtrl.offset) _menuScrollCtrl.jumpTo(next);
          }
        }
      }
    }
    // 1. Check horizontal quick-action tiles first
    for (var i = 0; i < _quickKeys.length; i++) {
      if (!widget.quickActions[i].enabled) continue;
      final box = _quickKeys[i].currentContext?.findRenderObject();
      if (box is RenderBox && box.hasSize && box.attached) {
        final p0 = box.localToGlobal(Offset.zero);
        final p1 = box.localToGlobal(box.size.bottomRight(Offset.zero));
        if ((p1.dx - p0.dx).abs() < 4.0 || (p1.dy - p0.dy).abs() < 4.0) {
          continue;
        }
        final raw = Rect.fromPoints(p0, p1);
        final globalRect = Rect.fromLTRB(
          raw.left - (i == 0 ? 32.0 : 3.0),
          raw.top - 4.0,
          raw.right + (i == _quickKeys.length - 1 ? 32.0 : 3.0),
          raw.bottom + 4.0,
        );
        if (globalRect.contains(globalPos)) {
          _setHoveredQuick(i, withHaptic: true);
          return;
        }
      }
    }
    // 2. Check vertical menu rows (with a wide ±48dp curved-thumb scrub corridor)
    for (var i = 0; i < _rowKeys.length; i++) {
      if (!widget.items[i].enabled) continue;
      final box = _rowKeys[i].currentContext?.findRenderObject();
      if (box is RenderBox && box.hasSize && box.attached) {
        final p0 = box.localToGlobal(Offset.zero);
        final p1 = box.localToGlobal(box.size.bottomRight(Offset.zero));
        if ((p1.dx - p0.dx).abs() < 4.0 || (p1.dy - p0.dy).abs() < 4.0) {
          continue;
        }
        final rawRect = Rect.fromPoints(p0, p1);
        final hitRect = Rect.fromLTRB(
          rawRect.left - _scrubHorizontalCorridor,
          rawRect.top - 1.5,
          rawRect.right + _scrubHorizontalCorridor,
          rawRect.bottom + 1.5,
        );
        if (hitRect.contains(globalPos)) {
          _setHoveredRow(i, withHaptic: true);
          return;
        }
      }
    }
    // 3. Divider hysteresis: when sliding across a 7dp section divider or header/quick separator
    //    inside the platter's vertical span + ±48dp corridor, retain the active hover lens instead
    //    of dropping selection mid-arc! Clear only when exiting the platter corridor onto the scrim.
    if ((_hoveredRowIndex != null || _hoveredQuickIndex != null) &&
        _isInsidePlatterScrubCorridor(globalPos, verticalMargin: 6.0)) {
      return;
    }
    _clearHover();
  }

  void _commitScrubIfHovered() {
    if (!_scrubArmed) {
      _clearHover();
      return;
    }
    if (_hoveredQuickIndex != null) {
      final idx = _hoveredQuickIndex!;
      // Destructive actions NEVER auto-fire on 1-gesture hold-release; leave menu open for explicit tap!
      if (idx >= 0 && idx < widget.quickActions.length && widget.quickActions[idx].destructive) {
        _clearHover();
        return;
      }
      _clearHover();
      _activateQuickAction(idx);
      return;
    }
    if (_hoveredRowIndex != null) {
      final idx = _hoveredRowIndex!;
      if (idx >= 0 && idx < widget.items.length && widget.items[idx].destructive) {
        _clearHover();
        return;
      }
      _clearHover();
      _activateRow(idx);
      return;
    }
    _clearHover();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final pad = MediaQuery.paddingOf(context);
    final viewPad = MediaQuery.viewPaddingOf(context);
    final viewInsets = MediaQuery.viewInsetsOf(context);
    final safeTop = math.max(pad.top, viewPad.top) + 8.0;
    final safeBottom = math.max(math.max(pad.bottom, viewPad.bottom), viewInsets.bottom) + 8.0;
    final textScale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 1.45);
    final reduceMotion = GrassBagMotion.reduceMotion(context);

    final hasHeader = (widget.headerTitle != null && widget.headerTitle!.trim().isNotEmpty) ||
        (widget.headerSubtitle != null && widget.headerSubtitle!.trim().isNotEmpty);
    final hasQuick = widget.quickActions.isNotEmpty;

    final estHeaderH = hasHeader
        ? ((widget.headerSubtitle != null && widget.headerSubtitle!.trim().isNotEmpty)
            ? 44.0
            : 32.0)
        : 0.0;
    final estQuickH = hasQuick ? 66.0 : 0.0;
    final estItemsH = widget.items.fold<double>(
      12.0,
      (acc, it) =>
          acc +
          (it.subtitle != null && it.subtitle!.isNotEmpty ? 52.0 : 42.0) +
          (it.dividerBefore ? 7.0 : 0.0),
    );
    final estH = (estHeaderH + estQuickH + estItemsH) * textScale;

    final targetRect = widget.resolveTargetRect?.call() ?? _liveTargetRect ?? widget.targetRect;
    // Balanced iOS 26 `UIMenu` ambient scrim: crisp contrast for menu legibility over dense chat
    // prose while keeping the real in-place trigger and Liquid Glass bar clearly visible.
    final scrimColor =
        t.isDark ? const Color(0x3A040810) : const Color(0x180B1524);

    final hoveredRowIsDestructive = _hoveredRowIndex != null &&
        _hoveredRowIndex! < widget.items.length &&
        widget.items[_hoveredRowIndex!].destructive;
    final hoveredQuickIsDestructive = _hoveredQuickIndex != null &&
        _hoveredQuickIndex! < widget.quickActions.length &&
        widget.quickActions[_hoveredQuickIndex!].destructive;

    return Semantics(
      scopesRoute: true,
      explicitChildNodes: true,
      child: IgnorePointer(
        ignoring: _didPop,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final mqSize = MediaQuery.sizeOf(context);
            final overlaySize = Size(
              constraints.maxWidth.isFinite && constraints.maxWidth > 0
                  ? constraints.maxWidth
                  : mqSize.width,
              constraints.maxHeight.isFinite && constraints.maxHeight > 0
                  ? constraints.maxHeight
                  : mqSize.height,
            );
            final double menuW = (widget.menuWidth ?? (hasQuick ? 256.0 : 244.0))
                .clamp(204.0, math.max(204.0, overlaySize.width - 20.0))
                .toDouble();

            const double gap = 10.0;
            final placement = _GrassBagContextMenuLayoutDelegate.resolveGeometry(
              overlaySize: overlaySize,
              menuWidth: menuW,
              estimatedHeight: estH,
              safeTop: safeTop,
              safeBottom: safeBottom,
              gap: gap,
              targetRect: targetRect,
              globalAnchor: widget.globalAnchor,
              initialFingerPosition: widget.initialFingerPosition != null ? _initialFingerPos : null,
              preferAbove: widget.preferAbove,
            );

            // Ergonomic iOS 26 thumb-first ordering:
            // - Downward menus (`placement.openDown`): Header -> QuickActions -> items[0 .. N-1]
            //   so primary actions sit closest to the top trigger.
            // - Upward menus (`!placement.openDown`): Header -> items[N-1 .. 0] -> QuickActions
            //   so QuickActions & `items[0]` sit right next to the user's thumb at the bottom,
            //   while secondary/destructive actions (`items.last`) stay safely at the top!
            final upwardErgonomic = !placement.openDown;
            final orderedIndices = List<int>.generate(
              widget.items.length,
              (pos) => upwardErgonomic ? (widget.items.length - 1 - pos) : pos,
            );

            Widget? quickStripSection;
            if (hasQuick) {
              quickStripSection = Stack(
                key: _quickStripKey,
                children: [
                  if (_hoveredQuickRect != null)
                    ListenableBuilder(
                      listenable: Listenable.merge([_quickLeftSpring, _quickWidthSpring]),
                      builder: (_, child) => Positioned(
                        left: _quickLeftSpring.value,
                        top: _hoveredQuickRect!.top,
                        width: math.max(0.0, _quickWidthSpring.value),
                        height: _hoveredQuickRect!.height,
                        child: child!,
                      ),
                      child: IgnorePointer(
                        child: AnimatedOpacity(
                          opacity: _hoveredQuickIndex != null ? 1.0 : 0.0,
                          duration: GrassBagMotion.duration(
                            context,
                            const Duration(milliseconds: 110),
                          ),
                          child: _LiquidMenuSelectionLens(
                            borderRadius: _menuInnerRadius,
                            destructive: hoveredQuickIsDestructive,
                          ),
                        ),
                      ),
                    ),
                  Row(
                    children: [
                      for (var i = 0; i < widget.quickActions.length; i++) ...[
                        if (i > 0) const SizedBox(width: 4),
                        Expanded(
                          child: _GrassBagContextMenuQuickTile(
                            key: _quickKeys[i],
                            action: widget.quickActions[i],
                            activeHover: _hoveredQuickIndex == i,
                            onHoverChanged: (hovering) {
                              if (hovering) {
                                _setHoveredQuick(i);
                              } else if (_hoveredQuickIndex == i) {
                                _setHoveredQuick(null);
                              }
                            },
                            onSelect: () => _activateQuickAction(i),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              );
            }

            Widget? itemsStackSection;
            if (widget.items.isNotEmpty) {
              itemsStackSection = Stack(
                key: _listStackKey,
                children: [
                  if (_hoveredRowRect != null)
                    ListenableBuilder(
                      listenable: Listenable.merge([_rowTopSpring, _rowHeightSpring]),
                      builder: (_, child) => Positioned(
                        left: 0,
                        right: 0,
                        top: _rowTopSpring.value,
                        height: math.max(0.0, _rowHeightSpring.value),
                        child: child!,
                      ),
                      child: IgnorePointer(
                        child: AnimatedOpacity(
                          opacity: _hoveredRowIndex != null ? 1.0 : 0.0,
                          duration: GrassBagMotion.duration(
                            context,
                            const Duration(milliseconds: 110),
                          ),
                          child: _LiquidMenuSelectionLens(
                            borderRadius: _menuInnerRadius,
                            destructive: hoveredRowIsDestructive,
                          ),
                        ),
                      ),
                    ),
                  Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var pos = 0; pos < orderedIndices.length; pos++) ...[
                        if (pos > 0 &&
                            (upwardErgonomic
                                ? widget.items[orderedIndices[pos - 1]].dividerBefore
                                : widget.items[orderedIndices[pos]].dividerBefore))
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 3),
                            child: Divider(
                              height: 0.5,
                              thickness: 0.5,
                              indent: 8,
                              endIndent: 8,
                              color: t.sep,
                            ),
                          ),
                        _GrassBagContextMenuRow(
                          key: _rowKeys[orderedIndices[pos]],
                          item: widget.items[orderedIndices[pos]],
                          activeHover: _hoveredRowIndex == orderedIndices[pos],
                          onHoverChanged: (hovering) {
                            final itemIdx = orderedIndices[pos];
                            if (hovering) {
                              _setHoveredRow(itemIdx);
                            } else if (_hoveredRowIndex == itemIdx) {
                              _setHoveredRow(null);
                            }
                          },
                          onSelect: () => _activateRow(orderedIndices[pos]),
                        ),
                      ],
                    ],
                  ),
                ],
              );
            }

            final platterContent = SizedBox(
              key: _platterBoxKey,
              width: menuW,
              child: Material(
                type: MaterialType.transparency,
                child: GrassBagGlass(
                  tier: widget.tier,
                  borderRadius: 22,
                  elevated: true,
                  useSheetSettings: true,
                  interactiveGlow: false,
                  clipBehavior: Clip.antiAlias,
                  padding: const EdgeInsets.all(6),
                  child: ConstrainedBox(
                    key: _scrollViewportKey,
                    constraints: BoxConstraints(maxHeight: placement.maxPlatterHeight),
                    child: SingleChildScrollView(
                      controller: _menuScrollCtrl,
                      physics: const BouncingScrollPhysics(),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (hasHeader) ...[
                            Padding(
                              padding: const EdgeInsets.fromLTRB(11, 4, 11, 6),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  if (widget.headerTitle != null &&
                                      widget.headerTitle!.trim().isNotEmpty)
                                    Text(
                                      widget.headerTitle!,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12.0,
                                        fontWeight: FontWeight.w600,
                                        letterSpacing: -0.1,
                                        color: t.text2,
                                      ),
                                    ),
                                  if (widget.headerSubtitle != null &&
                                      widget.headerSubtitle!.trim().isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 1.5),
                                      child: Text(
                                        widget.headerSubtitle!,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 10.5,
                                          fontWeight: FontWeight.w500,
                                          color: t.text3,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            Divider(
                              height: 0.5,
                              thickness: 0.5,
                              indent: 6,
                              endIndent: 6,
                              color: t.sep,
                            ),
                            const SizedBox(height: 4),
                          ],
                          if (!upwardErgonomic && quickStripSection != null) ...[
                            quickStripSection,
                            if (itemsStackSection != null) ...[
                              const SizedBox(height: 5),
                              Divider(
                                height: 0.5,
                                thickness: 0.5,
                                indent: 6,
                                endIndent: 6,
                                color: t.sep,
                              ),
                              const SizedBox(height: 3),
                            ],
                          ],
                          if (itemsStackSection != null) itemsStackSection,
                          if (upwardErgonomic && quickStripSection != null) ...[
                            if (itemsStackSection != null) ...[
                              const SizedBox(height: 3),
                              Divider(
                                height: 0.5,
                                thickness: 0.5,
                                indent: 6,
                                endIndent: 6,
                                color: t.sep,
                              ),
                              const SizedBox(height: 5),
                            ],
                            quickStripSection,
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );

            return Stack(
              children: [
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _dismiss,
                    child: AnimatedBuilder(
                      animation: _scrimCurve,
                      builder: (_, __) => ColoredBox(
                        color: scrimColor.withValues(alpha: scrimColor.a * _scrimCurve.value),
                      ),
                    ),
                  ),
                ),
                Positioned.fill(
                  child: CustomSingleChildLayout(
                    delegate: _GrassBagContextMenuLayoutDelegate(
                      placement: placement,
                      menuWidth: menuW,
                      safeTop: safeTop,
                      safeBottom: safeBottom,
                      gap: gap,
                      targetRect: targetRect,
                      globalAnchor: widget.globalAnchor,
                    ),
                    child: GrassBagMaterializeTransition(
                      animation: _controller,
                      tier: widget.tier,
                      alignment: Alignment(
                        placement.alignX,
                        placement.openDown ? -1.0 : 1.0,
                      ),
                      scaleFrom: reduceMotion ? 1.0 : 0.86,
                      scaleCurve: reduceMotion ? Curves.easeOut : _bloomCurve,
                      contentSigma: 0.0,
                      child: platterContent,
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _ContextMenuPlacementSpec {
  const _ContextMenuPlacementSpec({
    required this.openDown,
    required this.left,
    required this.alignX,
    required this.maxPlatterHeight,
  });

  final bool openDown;
  final double left;
  final double alignX;
  final double maxPlatterHeight;
}

class _GrassBagContextMenuLayoutDelegate extends SingleChildLayoutDelegate {
  const _GrassBagContextMenuLayoutDelegate({
    required this.placement,
    required this.menuWidth,
    required this.safeTop,
    required this.safeBottom,
    required this.gap,
    required this.targetRect,
    required this.globalAnchor,
  });

  final _ContextMenuPlacementSpec placement;
  final double menuWidth;
  final double safeTop;
  final double safeBottom;
  final double gap;
  final Rect? targetRect;
  final Offset? globalAnchor;

  static const double _kEdgeMargin = 10.0;

  static _ContextMenuPlacementSpec resolveGeometry({
    required Size overlaySize,
    required double menuWidth,
    required double estimatedHeight,
    required double safeTop,
    required double safeBottom,
    required double gap,
    required Rect? targetRect,
    required Offset? globalAnchor,
    required Offset? initialFingerPosition,
    required bool? preferAbove,
  }) {
    final bool openDown;
    final double rawLeft;
    final double anchorX;
    final double maxPlatterH;

    if (targetRect != null) {
      final availAbove = math.max(0.0, targetRect.top - gap - safeTop);
      final availBelow =
          math.max(0.0, (overlaySize.height - safeBottom) - (targetRect.bottom + gap));
      if (preferAbove == true) {
        openDown = availAbove < math.min(estimatedHeight, 150.0) && availBelow > availAbove;
      } else if (preferAbove == false) {
        openDown = availBelow >= math.min(estimatedHeight, 150.0) || availBelow >= availAbove;
      } else {
        openDown = availBelow >= estimatedHeight || availBelow >= availAbove;
      }
      final chosenSideAvail = openDown ? availBelow : availAbove;
      // Subtract the platter's outer `EdgeInsets.all(6)` (`12.0` vertical) so `childSize.height`
      // never exceeds `chosenSideAvail` and clamps down over the held trigger under the thumb!
      maxPlatterH = math.max(96.0, chosenSideAvail - 12.0);

      final isWideRow = targetRect.width >= menuWidth * 0.85;
      if (isWideRow) {
        if (targetRect.width > menuWidth + 12.0 && initialFingerPosition != null) {
          // Wide card/list row: center around the thumb's X position clamped cleanly inside row bounds
          // so right-handed holds on sidebar/session/turn rows open directly beneath the thumb!
          anchorX = initialFingerPosition.dx.clamp(targetRect.left + 20.0, targetRect.right - 20.0);
          final minRowLeft = math.min(targetRect.left, targetRect.right - menuWidth);
          final maxRowLeft = math.max(targetRect.left, targetRect.right - menuWidth);
          rawLeft = (anchorX - menuWidth * 0.5).clamp(minRowLeft, maxRowLeft);
        } else {
          rawLeft = targetRect.left;
          anchorX = targetRect.left + math.min(36.0, menuWidth * 0.25);
        }
      } else {
        // Native iOS `UIMenu` control edge alignment (never drifts when label length changes!):
        if (targetRect.left < overlaySize.width * 0.34) {
          rawLeft = targetRect.left;
          anchorX = targetRect.center.dx;
        } else if (targetRect.right > overlaySize.width * 0.66) {
          rawLeft = targetRect.right - menuWidth;
          anchorX = targetRect.center.dx;
        } else {
          rawLeft = targetRect.center.dx - menuWidth * 0.5;
          anchorX = targetRect.center.dx;
        }
      }
    } else {
      final anchor = globalAnchor ?? Offset(overlaySize.width * 0.5, overlaySize.height * 0.45);
      final availAbove = math.max(0.0, anchor.dy - gap - safeTop);
      final availBelow = math.max(0.0, (overlaySize.height - safeBottom) - (anchor.dy + gap));
      openDown = preferAbove == true
          ? (availAbove < math.min(estimatedHeight, 150.0) && availBelow > availAbove)
          : (availBelow >= estimatedHeight || availBelow >= availAbove);
      maxPlatterH = math.max(96.0, (openDown ? availBelow : availAbove) - 12.0);
      final openRight = anchor.dx + menuWidth + _kEdgeMargin <= overlaySize.width;
      rawLeft = openRight ? anchor.dx : (anchor.dx - menuWidth);
      anchorX = anchor.dx;
    }

    final left = rawLeft
        .clamp(
          _kEdgeMargin,
          math.max(_kEdgeMargin, overlaySize.width - menuWidth - _kEdgeMargin),
        )
        .toDouble();
    final alignX = ((anchorX - left) / menuWidth * 2.0 - 1.0).clamp(-0.92, 0.92).toDouble();
    return _ContextMenuPlacementSpec(
      openDown: openDown,
      left: left,
      alignX: alignX,
      maxPlatterHeight: maxPlatterH,
    );
  }

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    return BoxConstraints(
      minWidth: menuWidth,
      maxWidth: menuWidth,
      maxHeight: math.max(96.0, constraints.maxHeight - safeTop - safeBottom),
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final minY = safeTop;
    final maxY = math.max(minY, size.height - safeBottom - childSize.height);
    final double rawY;
    if (targetRect != null) {
      rawY = placement.openDown
          ? (targetRect!.bottom + gap)
          : (targetRect!.top - gap - childSize.height);
    } else {
      final anchor = globalAnchor ?? Offset(size.width * 0.5, size.height * 0.45);
      rawY = placement.openDown
          ? (anchor.dy + gap)
          : (anchor.dy - gap - childSize.height);
    }
    return Offset(placement.left, rawY.clamp(minY, maxY));
  }

  @override
  bool shouldRelayout(covariant _GrassBagContextMenuLayoutDelegate oldDelegate) =>
      oldDelegate.placement.openDown != placement.openDown ||
      oldDelegate.placement.left != placement.left ||
      oldDelegate.placement.maxPlatterHeight != placement.maxPlatterHeight ||
      oldDelegate.menuWidth != menuWidth ||
      oldDelegate.safeTop != safeTop ||
      oldDelegate.safeBottom != safeBottom ||
      oldDelegate.targetRect != targetRect ||
      oldDelegate.globalAnchor != globalAnchor;
}

/// Luminous translucent Apple iOS 27 sliding glass lens highlight pill gliding smoothly
/// behind hovered/scrubbed rows and quick-action tiles (zero nested BackdropFilter!).
class _LiquidMenuSelectionLens extends StatelessWidget {
  const _LiquidMenuSelectionLens({
    required this.borderRadius,
    this.destructive = false,
  });

  final double borderRadius;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final fillColor = destructive
        ? t.err.withValues(alpha: t.isDark ? 0.24 : 0.13)
        : (t.isDark
            ? Colors.white.withValues(alpha: 0.14)
            : Colors.black.withValues(alpha: 0.075));
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: fillColor,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(borderRadius),
        ),
      ),
    );
  }
}

class _GrassBagContextMenuQuickTile extends StatefulWidget {
  const _GrassBagContextMenuQuickTile({
    super.key,
    required this.action,
    required this.activeHover,
    required this.onHoverChanged,
    required this.onSelect,
  });

  final GrassBagContextMenuQuickAction action;
  final bool activeHover;
  final ValueChanged<bool> onHoverChanged;
  final VoidCallback onSelect;

  @override
  State<_GrassBagContextMenuQuickTile> createState() =>
      _GrassBagContextMenuQuickTileState();
}

class _GrassBagContextMenuQuickTileState
    extends State<_GrassBagContextMenuQuickTile> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final a = widget.action;
    final fg = !a.enabled
        ? t.text3.withValues(alpha: 0.45)
        : (a.destructive
            ? t.err
            : (a.selected ? (a.accentColor ?? t.primary) : (a.accentColor ?? t.text)));
    final baseFill = a.selected
        ? (a.accentColor ?? t.primary).withValues(alpha: t.isDark ? 0.18 : 0.10)
        : (t.isDark
            ? Colors.white.withValues(alpha: 0.055)
            : Colors.black.withValues(alpha: 0.032));
    final active = _pressed || widget.activeHover;

    return Semantics(
      button: true,
      enabled: a.enabled,
      selected: a.selected,
      label: a.label,
      child: MouseRegion(
        cursor: a.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => widget.onHoverChanged(true),
        onExit: (_) => widget.onHoverChanged(false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: a.enabled
              ? (_) {
                  setState(() => _pressed = true);
                  widget.onHoverChanged(true);
                }
              : null,
          onTapUp: (_) => setState(() => _pressed = false),
          onTapCancel: () {
            setState(() => _pressed = false);
            widget.onHoverChanged(false);
          },
          onTap: a.enabled ? widget.onSelect : null,
          child: AnimatedScale(
            scale: _pressed && !GrassBagMotion.reduceMotion(context) ? 0.96 : 1.0,
            duration: GrassBagMotion.duration(context, const Duration(milliseconds: 110)),
            curve: Curves.easeOutCubic,
            child: DecoratedBox(
              decoration: ShapeDecoration(
                color: widget.activeHover ? Colors.transparent : baseFill,
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(
                    _GrassBagGlassContextMenuViewState._menuInnerRadius,
                  ),
                  side: BorderSide(
                    color: a.selected && !widget.activeHover
                        ? (a.accentColor ?? t.primary).withValues(alpha: t.isDark ? 0.30 : 0.22)
                        : Colors.transparent,
                    width: 0.6,
                  ),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 9),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(a.icon, size: 18, color: fg),
                    const SizedBox(height: 4),
                    Text(
                      a.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: a.selected || active ? FontWeight.w600 : FontWeight.w500,
                        letterSpacing: -0.1,
                        color: fg,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _GrassBagContextMenuRow extends StatefulWidget {
  const _GrassBagContextMenuRow({
    super.key,
    required this.item,
    required this.activeHover,
    required this.onHoverChanged,
    required this.onSelect,
  });

  final GrassBagContextMenuItem item;
  final bool activeHover;
  final ValueChanged<bool> onHoverChanged;
  final VoidCallback onSelect;

  @override
  State<_GrassBagContextMenuRow> createState() => _GrassBagContextMenuRowState();
}

class _GrassBagContextMenuRowState extends State<_GrassBagContextMenuRow> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final item = widget.item;
    final accent = item.accentColor ?? t.primary;
    final fg = !item.enabled
        ? t.text3.withValues(alpha: 0.45)
        : (item.destructive
            ? t.err
            : (item.selected ? accent : t.text));
    final iconColor = !item.enabled
        ? t.text3.withValues(alpha: 0.40)
        : (item.destructive
            ? t.err
            : (item.selected
                ? accent
                : (item.accentColor ?? t.text.withValues(alpha: 0.86))));
    final staticSelectedBg = item.selected && !widget.activeHover
        ? accent.withValues(alpha: t.isDark ? 0.14 : 0.085)
        : accent.withValues(alpha: 0.0);

    return Semantics(
      button: true,
      enabled: item.enabled,
      selected: item.selected,
      label: item.label,
      child: MouseRegion(
        cursor: item.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => widget.onHoverChanged(true),
        onExit: (_) => widget.onHoverChanged(false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: item.enabled
              ? (_) {
                  setState(() => _pressed = true);
                  widget.onHoverChanged(true);
                }
              : null,
          onTapUp: (_) => setState(() => _pressed = false),
          onTapCancel: () {
            setState(() => _pressed = false);
            widget.onHoverChanged(false);
          },
          onTap: item.enabled ? widget.onSelect : null,
          child: AnimatedScale(
            scale: _pressed && !GrassBagMotion.reduceMotion(context)
                ? 0.985
                : 1.0,
            duration: GrassBagMotion.duration(context, const Duration(milliseconds: 110)),
            curve: Curves.easeOutCubic,
            child: AnimatedContainer(
              duration: GrassBagMotion.duration(context, const Duration(milliseconds: 110)),
              curve: Curves.easeOutCubic,
              constraints: const BoxConstraints(minHeight: 42),
              alignment: Alignment.centerLeft,
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
              decoration: ShapeDecoration(
                color: staticSelectedBg,
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(
                    _GrassBagGlassContextMenuViewState._menuInnerRadius,
                  ),
                  side: BorderSide(
                    color: item.selected && !widget.activeHover
                        ? accent.withValues(alpha: t.isDark ? 0.28 : 0.20)
                        : accent.withValues(alpha: 0.0),
                    width: 0.6,
                  ),
                ),
              ),
              child: Row(
                children: [
                  SizedBox(
                    width: 20,
                    child: Center(
                      child: Icon(item.icon, size: 17, color: iconColor),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(
                              child: Text(
                                item.label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: item.selected || item.destructive || widget.activeHover
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  letterSpacing: -0.15,
                                  color: fg,
                                ),
                              ),
                            ),
                            if (item.badge != null && item.badge!.isNotEmpty) ...[
                              const SizedBox(width: 6),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5.5,
                                  vertical: 1.2,
                                ),
                                decoration: ShapeDecoration(
                                  color: accent.withValues(alpha: t.isDark ? 0.18 : 0.11),
                                  shape: const StadiumBorder(),
                                ),
                                child: Text(
                                  item.badge!,
                                  style: TextStyle(
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w600,
                                    color: accent,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        if (item.subtitle != null && item.subtitle!.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(top: 1.5),
                            child: Text(
                              item.subtitle!,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: widget.activeHover ? t.text2 : t.text3,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  if (item.trailing != null) ...[
                    const SizedBox(width: 8),
                    item.trailing!,
                  ],
                  if (item.selected) ...[
                    const SizedBox(width: 8),
                    Icon(CupertinoIcons.checkmark_alt, size: 15.5, color: accent),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Builds GrassBag's unified floating Apple Liquid Glass text selection toolbar
/// with single-pass atomic reveal (glass shell, drop shadow, dividers, icons, and
/// labels animate in strict 1:1 lock-step with zero empty-shell intermediate frame).
Widget buildGrassBagGlassSelectionToolbar({
  required TextSelectionToolbarAnchors anchors,
  required List<ContextMenuButtonItem> buttonItems,
}) {
  if (buttonItems.isEmpty) return const SizedBox.shrink();
  return _GrassBagGlassSelectionToolbar(
    anchors: anchors,
    buttonItems: buttonItems,
  );
}

/// Floating Apple iOS 26 Liquid Glass horizontal text selection toolbar for `TextField` /
/// `CupertinoTextField` (replaces plain gray Material / Cupertino popup menus!).
Widget buildGrassBagEditableContextMenu(
  BuildContext context,
  EditableTextState editableTextState,
) {
  final items = editableTextState.contextMenuButtonItems;
  if (items.isEmpty) return const SizedBox.shrink();
  return _GrassBagGlassSelectionToolbar(
    anchors: editableTextState.contextMenuAnchors,
    buttonItems: items,
  );
}

/// Editable text selection toolbar that also supports pasting binary clipboard items
/// (e.g. screenshots / copied images) when `Clipboard.kTextPlain` is empty.
EditableTextContextMenuBuilder buildGrassBagEditableContextMenuWithPasteFallback({
  Future<bool> Function()? onEmptyPlainClipboardPaste,
}) {
  if (onEmptyPlainClipboardPaste == null) {
    return buildGrassBagEditableContextMenu;
  }
  return (BuildContext context, EditableTextState editableTextState) {
    final rawItems = List<ContextMenuButtonItem>.of(
      editableTextState.contextMenuButtonItems,
    );
    // Avoid mounting a premature 1-button "[粘贴]" shell while Flutter is still
    // resolving async `Clipboard.hasStrings()` (`ClipboardStatus.unknown`), so
    // the toolbar always mounts on Frame 0 with its complete button set!
    if (editableTextState.clipboardStatus.value == ClipboardStatus.unknown &&
        rawItems.isEmpty) {
      return const SizedBox.shrink();
    }
    final pasteIndex = rawItems.indexWhere((b) => b.type == ContextMenuButtonType.paste);
    if (pasteIndex >= 0) {
      rawItems[pasteIndex] = ContextMenuButtonItem(
        type: ContextMenuButtonType.paste,
        label: rawItems[pasteIndex].label,
        onPressed: () {
          unawaited(() async {
            final plain = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
            if (!editableTextState.mounted) return;
            if (plain.isNotEmpty) {
              await editableTextState.pasteText(SelectionChangedCause.toolbar);
            } else {
              editableTextState.hideToolbar();
              await onEmptyPlainClipboardPaste();
            }
          }());
        },
      );
    } else {
      rawItems.add(
        ContextMenuButtonItem(
          type: ContextMenuButtonType.paste,
          onPressed: () {
            editableTextState.hideToolbar();
            unawaited(onEmptyPlainClipboardPaste());
          },
        ),
      );
    }
    return _GrassBagGlassSelectionToolbar(
      anchors: editableTextState.contextMenuAnchors,
      buttonItems: rawItems,
    );
  };
}

/// Joins an ancestor [SelectionArea] when already mounted inside one (e.g. the unified
/// chat [CustomScrollView] selection area), or mounts a local [SelectionArea] when
/// rendered standalone (e.g. isolated sheets or unit tests).
///
/// Avoiding nested [SelectionArea]s inside a scrollable is critical in Flutter: only a
/// [Scrollable] *descendant* of [SelectionArea] mounts `_ScrollableSelectionHandler`
/// and supports continuous cross-viewport edge auto-scrolling.
class GrassBagSelectableScope extends StatelessWidget {
  const GrassBagSelectableScope({
    super.key,
    required this.child,
    this.onSelectionChanged,
    this.contextMenuBuilder = buildGrassBagSelectableContextMenu,
  });

  final Widget child;
  final ValueChanged<SelectedContent?>? onSelectionChanged;
  final SelectableRegionContextMenuBuilder contextMenuBuilder;

  @override
  Widget build(BuildContext context) {
    if (SelectionContainer.maybeOf(context) != null) {
      return child;
    }
    return SelectionArea(
      onSelectionChanged: onSelectionChanged,
      contextMenuBuilder: contextMenuBuilder,
      child: child,
    );
  }
}

/// Edge-inset-aware auto-scroller placed *inside* a [SelectionArea] and *outside* a
/// vertical [ScrollView] (`CustomScrollView`, `ListView`, `SingleChildScrollView`).
///
/// Flutter's built-in `EdgeDraggingAutoScroller` only triggers when the dragged selection
/// edge moves strictly *outside* the scroll view's raw `RenderBox` bounds — which is
/// unreachable on edge-to-edge screens where floating Liquid Glass top headers and bottom
/// composer bars overlap the scroll view, and does not auto-scroll during mobile
/// long-press-drag (`continuous: false`).
///
/// This scope accounts for [topEdgeInset] / [bottomEdgeInset] (or dynamic resolvers) plus
/// a smooth [hotZoneExtent] inside the visible reading band, scrolls smoothly at
/// frame-rate-independent velocity, prevents blind overshoot behind floating bars while
/// scrolling, and supports BOTH teardrop handle dragging and long-press-and-drag.
class GrassBagSelectionAutoScrollScope extends StatefulWidget {
  const GrassBagSelectionAutoScrollScope({
    super.key,
    required this.scrollController,
    required this.child,
    this.topEdgeInset = 0.0,
    this.bottomEdgeInset = 0.0,
    this.resolveTopEdgeInset,
    this.resolveBottomEdgeInset,
    this.hotZoneExtent = 56.0,
    this.onAutoScrollActiveChanged,
    this.onAutoScrollStep,
  });

  final ScrollController scrollController;
  final Widget child;
  final double topEdgeInset;
  final double bottomEdgeInset;
  final double Function()? resolveTopEdgeInset;
  final double Function()? resolveBottomEdgeInset;
  final double hotZoneExtent;
  final ValueChanged<bool>? onAutoScrollActiveChanged;
  final ValueChanged<double>? onAutoScrollStep;

  @override
  State<GrassBagSelectionAutoScrollScope> createState() =>
      _GrassBagSelectionAutoScrollScopeState();
}

class _GrassBagSelectionAutoScrollScopeState
    extends State<GrassBagSelectionAutoScrollScope>
    with SingleTickerProviderStateMixin {
  late final _EdgeInsetAutoScrollSelectionDelegate _delegate;
  late final Ticker _autoScrollTicker;
  Duration? _lastTickElapsed;

  @override
  void initState() {
    super.initState();
    _autoScrollTicker = createTicker(_onAutoScrollTick);
    _delegate = _EdgeInsetAutoScrollSelectionDelegate(
      scrollController: widget.scrollController,
      getScopeContext: () => mounted ? context : null,
      getTopEdgeInset: () => widget.resolveTopEdgeInset?.call() ?? widget.topEdgeInset,
      getBottomEdgeInset: () =>
          widget.resolveBottomEdgeInset?.call() ?? widget.bottomEdgeInset,
      hotZoneExtent: widget.hotZoneExtent,
      onStartTicker: _ensureTickerRunning,
      onStopTicker: _stopTicker,
      onAutoScrollActiveChanged: widget.onAutoScrollActiveChanged,
      onAutoScrollStep: widget.onAutoScrollStep,
    );
  }

  void _ensureTickerRunning() {
    if (!mounted || _autoScrollTicker.isActive) return;
    _lastTickElapsed = null;
    _autoScrollTicker.start();
  }

  void _stopTicker() {
    if (_autoScrollTicker.isActive) {
      _autoScrollTicker.stop();
    }
    _lastTickElapsed = null;
  }

  void _onAutoScrollTick(Duration elapsed) {
    if (!mounted) {
      _stopTicker();
      return;
    }
    final prev = _lastTickElapsed;
    _lastTickElapsed = elapsed;
    final dtSec = prev == null
        ? 0.016
        : ((elapsed - prev).inMicroseconds / 1000000.0).clamp(0.004, 0.034);
    _delegate.stepAutoScroll(dtSec);
  }

  @override
  void didUpdateWidget(covariant GrassBagSelectionAutoScrollScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    _delegate.scrollController = widget.scrollController;
    _delegate.getTopEdgeInset =
        () => widget.resolveTopEdgeInset?.call() ?? widget.topEdgeInset;
    _delegate.getBottomEdgeInset =
        () => widget.resolveBottomEdgeInset?.call() ?? widget.bottomEdgeInset;
    _delegate.hotZoneExtent = widget.hotZoneExtent;
    _delegate.onAutoScrollActiveChanged = widget.onAutoScrollActiveChanged;
    _delegate.onAutoScrollStep = widget.onAutoScrollStep;
  }

  @override
  void dispose() {
    _stopTicker();
    _autoScrollTicker.dispose();
    _delegate.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final registrar = SelectionContainer.maybeOf(context);
    if (registrar == null) {
      return widget.child;
    }
    return SelectionContainer(
      registrar: registrar,
      delegate: _delegate,
      child: widget.child,
    );
  }
}

class _EdgeInsetAutoScrollSelectionDelegate
    extends MultiSelectableSelectionContainerDelegate {
  _EdgeInsetAutoScrollSelectionDelegate({
    required this.scrollController,
    required this.getScopeContext,
    required this.getTopEdgeInset,
    required this.getBottomEdgeInset,
    required this.hotZoneExtent,
    required this.onStartTicker,
    required this.onStopTicker,
    this.onAutoScrollActiveChanged,
    this.onAutoScrollStep,
  }) {
    GestureBinding.instance.pointerRouter.addGlobalRoute(_handleGlobalPointerEvent);
  }

  ScrollController scrollController;
  final BuildContext? Function() getScopeContext;
  double Function() getTopEdgeInset;
  double Function() getBottomEdgeInset;
  double hotZoneExtent;
  final VoidCallback onStartTicker;
  final VoidCallback onStopTicker;
  ValueChanged<bool>? onAutoScrollActiveChanged;
  ValueChanged<double>? onAutoScrollStep;

  final Set<int> _activePointers = <int>{};
  SelectionEdgeUpdateEvent? _lastHotEdgeEvent;
  double _currentVelocityPxPerSec = 0.0;
  int _edgeGeneration = 0;
  bool _postFrameEdgeSyncScheduled = false;
  bool _autoScrollActive = false;
  bool _disposed = false;

  void _setAutoScrollActive(bool next) {
    if (_autoScrollActive == next) return;
    _autoScrollActive = next;
    onAutoScrollActiveChanged?.call(next);
  }

  void _stopAutoScroll() {
    _currentVelocityPxPerSec = 0.0;
    _lastHotEdgeEvent = null;
    _postFrameEdgeSyncScheduled = false;
    onStopTicker();
    _setAutoScrollActive(false);
  }

  void _handleGlobalPointerEvent(PointerEvent event) {
    if (_disposed) return;
    if (event is PointerDownEvent) {
      _activePointers.add(event.pointer);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      _activePointers.remove(event.pointer);
      if (_activePointers.isEmpty) {
        _stopAutoScroll();
      }
    }
  }

  void stepAutoScroll(double dtSec) {
    if (_disposed || _activePointers.isEmpty || _currentVelocityPxPerSec == 0.0) {
      _stopAutoScroll();
      return;
    }
    final ScrollPosition? pos =
        (scrollController.hasClients && scrollController.positions.length == 1)
            ? scrollController.position
            : null;
    if (pos == null) {
      _stopAutoScroll();
      return;
    }
    final oldPixels = pos.pixels;
    final nextPixels = (oldPixels + _currentVelocityPxPerSec * dtSec)
        .clamp(pos.minScrollExtent, pos.maxScrollExtent);
    final delta = nextPixels - oldPixels;
    if (delta.abs() <= 0.05) {
      // Reached min/max scroll extent: run one final unclamped edge update and stop!
      final finalEvent = _lastHotEdgeEvent;
      _stopAutoScroll();
      if (finalEvent != null) {
        super.handleSelectionEdgeUpdate(finalEvent);
      }
      return;
    }
    pos.jumpTo(nextPixels);
    onAutoScrollStep?.call(delta);

    // After layout catches up to the new scroll offset, ensure selection extends onto newly
    // visible lines even for `continuous: false` gestures (Android long-press + drag down).
    final expectedGen = _edgeGeneration;
    if (!_postFrameEdgeSyncScheduled) {
      _postFrameEdgeSyncScheduled = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        _postFrameEdgeSyncScheduled = false;
        if (_disposed || _activePointers.isEmpty) return;
        // If `SelectableRegion` already dispatched its own continuous edge update this frame,
        // skip duplicate dispatch.
        if (_edgeGeneration != expectedGen) return;
        final pending = _lastHotEdgeEvent;
        if (pending != null) {
          handleSelectionEdgeUpdate(pending);
        }
      });
    }
  }

  @override
  void ensureChildUpdated(Selectable selectable) {
    // Child Scrollable's `_ScrollableSelectionContainerDelegate` already maintains
    // scroll-relative edge offsets and updates its own selectables on scroll.
  }

  @override
  SelectionResult handleClearSelection(ClearSelectionEvent event) {
    _stopAutoScroll();
    return super.handleClearSelection(event);
  }

  @override
  SelectionResult handleSelectionEdgeUpdate(SelectionEdgeUpdateEvent event) {
    _edgeGeneration++;

    final scopeCtx = getScopeContext();
    final renderObj = scopeCtx?.findRenderObject();
    final RenderBox? box =
        (renderObj is RenderBox && renderObj.hasSize) ? renderObj : null;
    final ScrollPosition? pos =
        (scrollController.hasClients && scrollController.positions.length == 1)
            ? scrollController.position
            : null;

    double velocityPxPerSec = 0.0;
    SelectionEdgeUpdateEvent effectiveEvent = event;

    if (box != null && pos != null) {
      final topLeft = box.localToGlobal(Offset.zero);
      final viewportTop = topLeft.dy;
      final viewportBottom = topLeft.dy + box.size.height;
      final topInset = getTopEdgeInset().clamp(0.0, math.max(0.0, box.size.height * 0.45));
      final bottomInset =
          getBottomEdgeInset().clamp(0.0, math.max(0.0, box.size.height * 0.45));
      final visibleTop = math.min(viewportBottom - 48.0, viewportTop + topInset);
      final visibleBottom = math.max(visibleTop + 48.0, viewportBottom - bottomInset);
      final effectiveHotZone =
          math.min(hotZoneExtent, math.max(20.0, (visibleBottom - visibleTop) * 0.22));

      final canScrollDown = pos.pixels < pos.maxScrollExtent - 0.5;
      final canScrollUp = pos.pixels > pos.minScrollExtent + 0.5;
      final dy = event.globalPosition.dy;

      final bottomDepth = dy - (visibleBottom - effectiveHotZone);
      final topDepth = (visibleTop + effectiveHotZone) - dy;

      if (bottomDepth > 0 && canScrollDown) {
        final t = (bottomDepth / (effectiveHotZone * 1.65)).clamp(0.0, 1.0);
        velocityPxPerSec = 140.0 + 820.0 * t * t;
        if (dy > visibleBottom) {
          final clampedPos = Offset(event.globalPosition.dx, visibleBottom - 4.0);
          effectiveEvent = event.type == SelectionEventType.endEdgeUpdate
              ? SelectionEdgeUpdateEvent.forEnd(
                  globalPosition: clampedPos,
                  granularity: event.granularity,
                )
              : SelectionEdgeUpdateEvent.forStart(
                  globalPosition: clampedPos,
                  granularity: event.granularity,
                );
        }
      } else if (topDepth > 0 && canScrollUp) {
        final t = (topDepth / (effectiveHotZone * 1.65)).clamp(0.0, 1.0);
        velocityPxPerSec = -(140.0 + 820.0 * t * t);
        if (dy < visibleTop) {
          final clampedPos = Offset(event.globalPosition.dx, visibleTop + 4.0);
          effectiveEvent = event.type == SelectionEventType.endEdgeUpdate
              ? SelectionEdgeUpdateEvent.forEnd(
                  globalPosition: clampedPos,
                  granularity: event.granularity,
                )
              : SelectionEdgeUpdateEvent.forStart(
                  globalPosition: clampedPos,
                  granularity: event.granularity,
                );
        }
      }
    }

    final result = super.handleSelectionEdgeUpdate(effectiveEvent);
    if (result == SelectionResult.pending) {
      // A nested scrollable (or Flutter's native outer edge scroller) is already scrolling.
      _currentVelocityPxPerSec = 0.0;
      _lastHotEdgeEvent = null;
      onStopTicker();
      return result;
    }

    if (velocityPxPerSec != 0.0 && pos != null) {
      _currentVelocityPxPerSec = velocityPxPerSec;
      _lastHotEdgeEvent = event;
      _setAutoScrollActive(true);
      onStartTicker();
      return SelectionResult.pending;
    }

    _stopAutoScroll();
    return result;
  }

  @override
  void dispose() {
    _disposed = true;
    _stopAutoScroll();
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_handleGlobalPointerEvent);
    super.dispose();
  }
}

/// Keeps a virtualized list item (`SliverList.builder` / `ListView.builder`) alive while
/// [keepAliveListenable] is `true` (e.g. while an active text selection is in progress),
/// preventing `SliverList.builder` from disposing the selection's start/end item when the
/// user auto-scrolls multiple screens away (which would otherwise truncate copied text
/// and trip Flutter's `startGlyphHeight` null crash).
///
/// Unlike wrapping each item in a `SelectionListener` / nested `SelectionContainer`, this
/// adds ZERO intermediate selection containers inside the scrollable and immediately
/// releases keep-alive as soon as the selection clears.
class GrassBagSelectionKeepAlive extends StatefulWidget {
  const GrassBagSelectionKeepAlive({
    super.key,
    required this.keepAliveListenable,
    required this.child,
  });

  final ValueListenable<bool> keepAliveListenable;
  final Widget child;

  @override
  State<GrassBagSelectionKeepAlive> createState() => _GrassBagSelectionKeepAliveState();
}

class _GrassBagSelectionKeepAliveState extends State<GrassBagSelectionKeepAlive>
    with AutomaticKeepAliveClientMixin {
  @override
  bool get wantKeepAlive => widget.keepAliveListenable.value;

  @override
  void initState() {
    super.initState();
    widget.keepAliveListenable.addListener(_onKeepAliveChanged);
  }

  @override
  void didUpdateWidget(covariant GrassBagSelectionKeepAlive oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.keepAliveListenable != widget.keepAliveListenable) {
      oldWidget.keepAliveListenable.removeListener(_onKeepAliveChanged);
      widget.keepAliveListenable.addListener(_onKeepAliveChanged);
      updateKeepAlive();
    }
  }

  void _onKeepAliveChanged() {
    if (!mounted) return;
    updateKeepAlive();
  }

  @override
  void dispose() {
    widget.keepAliveListenable.removeListener(_onKeepAliveChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return widget.child;
  }
}

/// Safely reads [SelectableRegionState.contextMenuAnchors], falling back cleanly if a
/// virtualized list ever evicted one selection endpoint (`startSelectionPoint == null`),
/// which otherwise throws a null-check error in Flutter's `SelectableRegionState.startGlyphHeight`.
TextSelectionToolbarAnchors _safeSelectableContextMenuAnchors(
  BuildContext context,
  SelectableRegionState state,
) {
  try {
    return state.contextMenuAnchors;
  } catch (_) {
    final size = MediaQuery.sizeOf(context);
    final pad = MediaQuery.paddingOf(context);
    final fallback = Offset(size.width * 0.5, pad.top + 96.0);
    return TextSelectionToolbarAnchors(primaryAnchor: fallback);
  }
}

/// Floating Apple iOS 26 Liquid Glass horizontal text selection toolbar for `SelectionArea`.
Widget buildGrassBagSelectableContextMenu(
  BuildContext context,
  SelectableRegionState selectableRegionState,
) {
  final items = selectableRegionState.contextMenuButtonItems;
  if (items.isEmpty) return const SizedBox.shrink();
  return _GrassBagGlassSelectionToolbar(
    anchors: _safeSelectableContextMenuAnchors(context, selectableRegionState),
    buttonItems: items,
  );
}

/// SelectionArea context menu with an extra `"引用回复"` action that extracts the
/// selected excerpt into the composer as a Markdown blockquote (`> excerpt\n\n`).
/// When [getSelectedText] is supplied (fed by `SelectionArea.onSelectionChanged`),
/// extraction is synchronous and NEVER touches the system clipboard!
Widget Function(BuildContext, SelectableRegionState)
    buildGrassBagSelectableContextMenuWithQuote({
  required ValueChanged<String> onQuoteSelectedText,
  String Function()? getSelectedText,
  String quoteLabel = '引用回复',
}) {
  return (BuildContext context, SelectableRegionState selectableRegionState) {
    final baseItems = List<ContextMenuButtonItem>.of(
      selectableRegionState.contextMenuButtonItems,
    );
    final directSelection = getSelectedText?.call().trim() ?? '';
    if (baseItems.isEmpty && directSelection.isEmpty) {
      return const SizedBox.shrink();
    }
    final copyItem = baseItems
        .where((b) => b.type == ContextMenuButtonType.copy && b.onPressed != null)
        .firstOrNull;
    final quoteItem = ContextMenuButtonItem(
      label: quoteLabel,
      onPressed: () {
        final directText = getSelectedText?.call().trim() ?? '';
        if (directText.isNotEmpty) {
          selectableRegionState.clearSelection();
          selectableRegionState.hideToolbar();
          onQuoteSelectedText(directText);
          return;
        }
        final prevClipFuture = Clipboard.getData(Clipboard.kTextPlain);
        copyItem?.onPressed?.call();
        selectableRegionState.hideToolbar();
        unawaited(() async {
          final prevText = (await prevClipFuture)?.text;
          await Future<void>.delayed(const Duration(milliseconds: 28));
          final copied = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim() ?? '';
          if (prevText != null && prevText != copied) {
            unawaited(Clipboard.setData(ClipboardData(text: prevText)));
          }
          if (copied.isNotEmpty) {
            onQuoteSelectedText(copied);
          }
        }());
      },
    );
    // Insert right after Copy (index 1) or at the start so it's immediately reachable
    final insertIdx = baseItems.isNotEmpty ? 1 : 0;
    baseItems.insert(insertIdx, quoteItem);
    return _GrassBagGlassSelectionToolbar(
      anchors: _safeSelectableContextMenuAnchors(context, selectableRegionState),
      buttonItems: baseItems,
    );
  };
}

class _GrassBagGlassSelectionToolbar extends StatefulWidget {
  const _GrassBagGlassSelectionToolbar({
    required this.anchors,
    required this.buttonItems,
  });

  final TextSelectionToolbarAnchors anchors;
  final List<ContextMenuButtonItem> buttonItems;

  @override
  State<_GrassBagGlassSelectionToolbar> createState() => _GrassBagGlassSelectionToolbarState();
}

class _GrassBagGlassSelectionToolbarState extends State<_GrassBagGlassSelectionToolbar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animCtrl;
  late final CurvedAnimation _revealAnim;

  bool _startedEntrance = false;

  @override
  void initState() {
    super.initState();
    _animCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 180),
      reverseDuration: const Duration(milliseconds: 130),
    );
    _revealAnim = CurvedAnimation(
      parent: _animCtrl,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
  }

  void _startEntranceIfReady() {
    if (_startedEntrance || widget.buttonItems.isEmpty) return;
    _startedEntrance = true;
    if (GrassBagMotion.reduceMotion(context)) {
      _animCtrl.value = 1.0;
    } else {
      _animCtrl.forward();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _startEntranceIfReady();
  }

  @override
  void didUpdateWidget(covariant _GrassBagGlassSelectionToolbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_startedEntrance && widget.buttonItems.isNotEmpty) {
      _startEntranceIfReady();
    }
  }

  @override
  void dispose() {
    _revealAnim.dispose();
    _animCtrl.dispose();
    super.dispose();
  }

  static (String, IconData?) _labelAndIcon(ContextMenuButtonItem item) {
    final custom = item.label?.trim();
    return switch (item.type) {
      ContextMenuButtonType.cut => ('剪切', CupertinoIcons.scissors),
      ContextMenuButtonType.copy => ('复制', CupertinoIcons.doc_on_doc),
      ContextMenuButtonType.paste => ('粘贴', CupertinoIcons.doc_on_clipboard),
      ContextMenuButtonType.selectAll => ('全选', CupertinoIcons.selection_pin_in_out),
      ContextMenuButtonType.delete => ('删除', CupertinoIcons.trash),
      ContextMenuButtonType.share => ('分享', CupertinoIcons.share),
      ContextMenuButtonType.lookUp => ('查询', CupertinoIcons.search),
      ContextMenuButtonType.searchWeb => ('搜索', CupertinoIcons.globe),
      ContextMenuButtonType.liveTextInput => ('文本识别', CupertinoIcons.viewfinder),
      ContextMenuButtonType.custom => (
          custom?.isNotEmpty == true ? custom! : '操作',
          custom == '引用回复' || custom == '引用提问'
              ? CupertinoIcons.quote_bubble
              : null,
        ),
    };
  }

  @override
  Widget build(BuildContext context) {
    if (widget.buttonItems.isEmpty) return const SizedBox.shrink();
    final t = GrassBagTokens.of(context);
    final pad = MediaQuery.paddingOf(context);
    final viewPad = MediaQuery.viewPaddingOf(context);
    final insets = MediaQuery.viewInsetsOf(context);
    final topClearance = math.max(pad.top, viewPad.top) + 10.0;
    final bottomClearance = math.max(math.max(pad.bottom, viewPad.bottom), insets.bottom) + 12.0;
    final tier = resolveAmbientGlassTier(context);

    final toolbar = Material(
      type: MaterialType.transparency,
      child: GrassBagGlass(
        tier: tier,
        borderRadius: 999,
        height: 40,
        elevated: true,
        interactiveGlow: false,
        useSheetSettings: false,
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 40),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < widget.buttonItems.length; i++) ...[
                  if (i > 0)
                    Container(
                      width: 0.6,
                      height: 18,
                      color: t.sep,
                    ),
                  _ToolbarActionPillItem(
                    label: _labelAndIcon(widget.buttonItems[i]).$1,
                    icon: _labelAndIcon(widget.buttonItems[i]).$2,
                    onPressed: widget.buttonItems[i].onPressed,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );

    return Builder(
      builder: (hostContext) {
        Offset primary = widget.anchors.primaryAnchor;
        Offset secondary = widget.anchors.secondaryAnchor ?? primary;
        final overlayBox = Overlay.maybeOf(hostContext, rootOverlay: true)
            ?.context
            .findRenderObject();
        if (overlayBox is RenderBox && overlayBox.hasSize && overlayBox.attached) {
          primary = overlayBox.globalToLocal(primary);
          secondary = overlayBox.globalToLocal(secondary);
        }
        final fitsAboveEst = (primary.dy - 12.0 - 42.0) >= topClearance;
        return CustomSingleChildLayout(
          delegate: _GrassBagSelectionToolbarLayoutDelegate(
            primaryAnchor: primary,
            secondaryAnchor: secondary,
            topClearance: topClearance,
            bottomClearance: bottomClearance,
          ),
          child: GrassBagMaterializeTransition(
            animation: _revealAnim,
            tier: tier,
            alignment: fitsAboveEst ? Alignment.bottomCenter : Alignment.topCenter,
            scaleFrom: GrassBagMotion.reduceMotion(hostContext) ? 1.0 : 0.92,
            scaleCurve: Curves.linear,
            contentSigma: 0.0,
            child: toolbar,
          ),
        );
      },
    );
  }
}

class _GrassBagSelectionToolbarLayoutDelegate extends SingleChildLayoutDelegate {
  const _GrassBagSelectionToolbarLayoutDelegate({
    required this.primaryAnchor,
    required this.secondaryAnchor,
    required this.topClearance,
    required this.bottomClearance,
  });

  final Offset primaryAnchor;
  final Offset secondaryAnchor;
  final double topClearance;
  final double bottomClearance;

  static const double _kScreenMargin = 12.0;
  static const double _kGapAbove = 12.0;
  static const double _kGapBelowHandles = 28.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final maxW = math.max(80.0, constraints.maxWidth - _kScreenMargin * 2);
    final maxH = math.max(40.0, constraints.maxHeight - topClearance - bottomClearance);
    return BoxConstraints(maxWidth: maxW, maxHeight: maxH);
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final minX = _kScreenMargin;
    final maxX = math.max(minX, size.width - childSize.width - _kScreenMargin);

    final minY = topClearance;
    final maxY = math.max(minY, size.height - bottomClearance - childSize.height);

    final aboveY = primaryAnchor.dy - _kGapAbove - childSize.height;
    final belowY = secondaryAnchor.dy + _kGapBelowHandles;

    final fitsAbove = aboveY >= minY && primaryAnchor.dy <= (size.height - bottomClearance + _kGapAbove);
    final fitsBelow = belowY <= maxY && secondaryAnchor.dy >= (minY - _kGapBelowHandles);

    final double resolvedY;
    final double anchorX;
    if (fitsAbove) {
      resolvedY = aboveY.clamp(minY, maxY);
      anchorX = primaryAnchor.dx;
    } else if (fitsBelow) {
      resolvedY = belowY.clamp(minY, maxY);
      anchorX = secondaryAnchor.dx;
    } else {
      // Multi-screen tall selection clipped at both top and bottom: float cleanly in the visible middle!
      final visibleTop = math.max(minY, primaryAnchor.dy);
      final visibleBottom = math.min(size.height - bottomClearance, secondaryAnchor.dy);
      resolvedY = ((visibleTop + visibleBottom) * 0.5 - childSize.height * 0.5).clamp(minY, maxY);
      anchorX = (primaryAnchor.dx + secondaryAnchor.dx) * 0.5;
    }

    final resolvedX = (anchorX - childSize.width * 0.5).clamp(minX, maxX);
    return Offset(resolvedX, resolvedY);
  }

  @override
  bool shouldRelayout(covariant _GrassBagSelectionToolbarLayoutDelegate oldDelegate) =>
      oldDelegate.primaryAnchor != primaryAnchor ||
      oldDelegate.secondaryAnchor != secondaryAnchor ||
      oldDelegate.topClearance != topClearance ||
      oldDelegate.bottomClearance != bottomClearance;
}

class _ToolbarActionPillItem extends StatelessWidget {
  const _ToolbarActionPillItem({
    required this.label,
    required this.icon,
    required this.onPressed,
  });

  final String label;
  final IconData? icon;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagSpringTap(
      onTap: () {
        HapticFeedback.selectionClick();
        onPressed?.call();
      },
      pressedScale: 0.92,
      enablePointerGlow: false,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (icon != null) ...[
              Icon(icon, size: 13.5, color: t.primary),
              const SizedBox(width: 4.5),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.15,
                color: t.text,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Crisp iOS 26 directional tab/subpage micro-transition (`175ms` fade + `±3%` horizontal slide).
/// Owns & disposes its [CurvedAnimation]s per child so switching tabs/views never leaks listeners.
class GrassBagDirectionalTabSwitcher extends StatefulWidget {
  const GrassBagDirectionalTabSwitcher({
    super.key,
    required this.child,
    this.direction = 1,
    this.duration = const Duration(milliseconds: 175),
    this.alignment = Alignment.topCenter,
  });

  final Widget child;
  final int direction;
  final Duration duration;
  final AlignmentGeometry alignment;

  @override
  State<GrassBagDirectionalTabSwitcher> createState() =>
      _GrassBagDirectionalTabSwitcherState();
}

class _GrassBagDirectionalTabSwitcherState
    extends State<GrassBagDirectionalTabSwitcher> {
  late final ValueNotifier<int> _liveDir = ValueNotifier<int>(widget.direction);

  @override
  void didUpdateWidget(covariant GrassBagDirectionalTabSwitcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.direction != widget.direction) {
      _liveDir.value = widget.direction;
    }
  }

  @override
  void dispose() {
    _liveDir.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    return AnimatedSwitcher(
      duration: reduceMotion ? const Duration(milliseconds: 60) : widget.duration,
      reverseDuration:
          reduceMotion ? const Duration(milliseconds: 50) : const Duration(milliseconds: 140),
      switchInCurve: Curves.linear,
      switchOutCurve: Curves.linear,
      layoutBuilder: (currentChild, previousChildren) => Stack(
        alignment: widget.alignment,
        fit: StackFit.passthrough,
        clipBehavior: Clip.none,
        children: [
          // Size strictly to `currentChild` on frame 1 so switching from a tall tab to a
          // short tab NEVER holds a stale 3600px scroll extent for 140ms before collapsing!
          for (final prev in previousChildren)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: prev,
            ),
          if (currentChild != null) currentChild,
        ],
      ),
      transitionBuilder: (w, anim) => _DirectionalSlideFadeTransition(
        animation: anim,
        directionNotifier: _liveDir,
        reduceMotion: reduceMotion,
        child: w,
      ),
      child: widget.child,
    );
  }
}

class _DirectionalSlideFadeTransition extends StatefulWidget {
  const _DirectionalSlideFadeTransition({
    required this.animation,
    required this.directionNotifier,
    required this.reduceMotion,
    required this.child,
  });

  final Animation<double> animation;
  final ValueNotifier<int> directionNotifier;
  final bool reduceMotion;
  final Widget child;

  @override
  State<_DirectionalSlideFadeTransition> createState() =>
      _DirectionalSlideFadeTransitionState();
}

class _DirectionalSlideFadeTransitionState
    extends State<_DirectionalSlideFadeTransition> {
  late CurvedAnimation _fadeCurve;
  late CurvedAnimation _slideCurve;

  void _init() {
    // Smooth overlapping crossfade (outgoing 0.0..0.72, incoming 0.0..1.0) so switching
    // card panes NEVER dips combined opacity to 0.0 (zero bare-canvas flash at t=0.45)!
    _fadeCurve = CurvedAnimation(
      parent: widget.animation,
      curve: Curves.easeOutCubic,
      reverseCurve: const Interval(0.28, 1.0, curve: Curves.easeIn),
    );
    _slideCurve = CurvedAnimation(
      parent: widget.animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
  }

  @override
  void initState() {
    super.initState();
    _init();
  }

  @override
  void didUpdateWidget(covariant _DirectionalSlideFadeTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      _fadeCurve.dispose();
      _slideCurve.dispose();
      _init();
    }
  }

  @override
  void dispose() {
    _fadeCurve.dispose();
    _slideCurve.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GrassBagMaterializeScope(
      animation: widget.animation,
      child: AnimatedBuilder(
        animation: widget.animation,
        child: widget.child,
        builder: (context, child) {
          final fade = _fadeCurve.value.clamp(0.0, 1.0);
          final dir = widget.reduceMotion ? 0 : widget.directionNotifier.value;
          if (dir == 0) {
            return GrassBagControlledOpacity(opacity: fade, child: child!);
          }
          // Read live direction + animation.status on EVERY tick so rapid 0->1->0
          // tab reversals slide outgoing tabs cleanly in the latest direction!
          final isOutgoing = widget.animation.status == AnimationStatus.reverse;
          final dx = (dir >= 0 ? 0.024 : -0.024) * (isOutgoing ? -1.0 : 1.0);
          final offsetX = dx * (1.0 - _slideCurve.value);
          return GrassBagControlledOpacity(
            opacity: fade,
            child: FractionalTranslation(
              translation: Offset(offsetX, 0),
              child: child,
            ),
          );
        },
      ),
    );
  }
}

/// Zero-`OpacityLayer` opacity widget at rest: when `opacity >= 0.999`, skips
/// `pushOpacity` and `alwaysNeedsCompositing` completely so resting widgets/glass
/// keep ZERO offscreen compositing layers (unlike `FadeTransition`!).
class GrassBagControlledOpacity extends SingleChildRenderObjectWidget {
  const GrassBagControlledOpacity({
    super.key,
    required this.opacity,
    super.child,
  });

  final double opacity;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderGrassBagControlledOpacity(opacity: opacity);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderObject renderObject,
  ) {
    (renderObject as _RenderGrassBagControlledOpacity).opacity = opacity;
  }
}

class _RenderGrassBagControlledOpacity extends RenderProxyBox {
  _RenderGrassBagControlledOpacity({required double opacity})
      : _opacity = opacity.clamp(0.0, 1.0);

  double _opacity;
  double get opacity => _opacity;
  set opacity(double value) {
    final next = value.clamp(0.0, 1.0);
    if ((_opacity - next).abs() < 0.0005) return;
    final prevCompositing = alwaysNeedsCompositing;
    final prevSemanticsVisible = _opacity > 0.001;
    _opacity = next;
    if (prevCompositing != alwaysNeedsCompositing) {
      markNeedsCompositingBitsUpdate();
    }
    if (prevSemanticsVisible != (_opacity > 0.001)) {
      markNeedsSemanticsUpdate();
    }
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => _opacity > 0.0 && _opacity < 0.999;

  @override
  void visitChildrenForSemantics(RenderObjectVisitor visitor) {
    if (_opacity > 0.001) {
      super.visitChildrenForSemantics(visitor);
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child == null || _opacity <= 0.001) {
      layer = null;
      return;
    }
    if (_opacity >= 0.999) {
      layer = null;
      context.paintChild(child!, offset);
      return;
    }
    layer = context.pushOpacity(
      offset,
      (_opacity * 255.0).round().clamp(0, 255),
      super.paint,
      oldLayer: layer as OpacityLayer?,
    );
  }
}

/// Route-aware Cupertino activity indicator that automatically pauses its ticker
/// whenever its enclosing route is covered or Reduce Motion is active.
class GrassBagActivityIndicator extends StatelessWidget {
  const GrassBagActivityIndicator({
    super.key,
    this.radius = 10.0,
    this.color,
    this.animating = true,
  });

  final double radius;
  final Color? color;
  final bool animating;

  @override
  Widget build(BuildContext context) {
    final isCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    final motionAllowed = !GrassBagMotion.reduceMotion(context);
    return RepaintBoundary(
      child: CupertinoActivityIndicator(
        radius: radius,
        color: color,
        animating: animating && isCurrent && motionAllowed,
      ),
    );
  }
}

/// Subtle, `RepaintBoundary`-isolated Apple Intelligence / iOS 26 shimmer text for active
/// thinking, waiting, and tool-execution headers. Automatically pauses when off-route,
/// when reduced-motion is active, or inside deterministic widget tests.
class GrassBagShimmerText extends StatefulWidget {
  const GrassBagShimmerText(
    this.text, {
    super.key,
    required this.style,
    this.highlightColor,
    this.maxLines = 1,
    this.overflow = TextOverflow.ellipsis,
    this.enabled = true,
  });

  final String text;
  final TextStyle style;
  final Color? highlightColor;
  final int maxLines;
  final TextOverflow overflow;
  final bool enabled;

  @override
  State<GrassBagShimmerText> createState() => _GrassBagShimmerTextState();
}

class _GrassBagShimmerTextState extends State<GrassBagShimmerText>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  bool _running = false;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1750),
    );
    GrassBagGlassConfig.thermalReliefLevelNotifier.addListener(_onThermalChanged);
  }

  void _onThermalChanged() {
    if (!mounted) return;
    final wasRunning = _running;
    _syncAnim();
    if (wasRunning != _running) {
      setState(() {});
    }
  }

  void _syncAnim() {
    final shouldRun = widget.enabled &&
        GrassBagGlassConfig.thermalReliefLevel < 2 &&
        WidgetsBinding.instance is WidgetsFlutterBinding &&
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.of(context)?.isCurrent ?? true) &&
        !GrassBagMotion.reduceMotion(context);
    if (shouldRun && !_running) {
      _running = true;
      _ctrl.repeat();
    } else if (!shouldRun && _running) {
      _running = false;
      _ctrl.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnim();
  }

  @override
  void didUpdateWidget(covariant GrassBagShimmerText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.enabled != widget.enabled) {
      _syncAnim();
    }
  }

  @override
  void dispose() {
    GrassBagGlassConfig.thermalReliefLevelNotifier.removeListener(_onThermalChanged);
    _measureTp?.dispose();
    _measureTp = null;
    _shimmerTp?.dispose();
    _shimmerTp = null;
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final baseColor = widget.style.color ?? t.text2;
    final hiColor = widget.highlightColor ?? (t.isDark ? Colors.white : t.text);
    if (!_running) {
      return Text(
        widget.text,
        maxLines: widget.maxLines,
        overflow: widget.overflow,
        style: widget.style,
      );
    }
    // TRUE zero-saveLayer 1-pass shimmer: paints directly via `TextStyle(foreground: Paint()..shader)`
    // quantized to 48 smooth steps (zero offscreen GPU render-pass breaks on Impeller!).
    final textDirection = Directionality.of(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final defaultStyle = DefaultTextStyle.of(context).style;
    final effectiveStyle = defaultStyle.merge(widget.style);
    final ellipsis = widget.overflow == TextOverflow.ellipsis ? '…' : null;
    return Semantics(
      label: widget.text,
      child: RepaintBoundary(
        child: LayoutBuilder(
          builder: (ctx, box) {
            final maxW = box.maxWidth.isFinite && box.maxWidth > 1.0
                ? box.maxWidth
                : double.infinity;
            final measureTp = _ensureMeasurePainter(
              text: widget.text,
              style: effectiveStyle,
              maxLines: widget.maxLines,
              ellipsis: ellipsis,
              textDirection: textDirection,
              textScaler: textScaler,
              maxW: maxW,
            );
            final size = Size(
              measureTp.width.clamp(1.0, maxW.isFinite ? maxW : measureTp.width.clamp(1.0, 2048.0)),
              measureTp.height.clamp(1.0, 256.0),
            );
            return SizedBox(
              width: size.width,
              height: size.height,
              child: CustomPaint(
                size: size,
                painter: _GrassBagShimmerTextPainter(
                  animation: _ctrl,
                  resolvePainter: (rect, stepBucket) => _ensureShimmerPainter(
                    rect: rect,
                    stepBucket: stepBucket,
                    text: widget.text,
                    style: effectiveStyle,
                    maxLines: widget.maxLines,
                    ellipsis: ellipsis,
                    textDirection: textDirection,
                    textScaler: textScaler,
                    maxW: maxW,
                    baseColor: baseColor,
                    hiColor: hiColor,
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  TextPainter? _measureTp;
  String? _measureSig;
  TextPainter? _shimmerTp;
  String? _shimmerSig;

  TextPainter _ensureMeasurePainter({
    required String text,
    required TextStyle style,
    required int maxLines,
    required String? ellipsis,
    required TextDirection textDirection,
    required TextScaler textScaler,
    required double maxW,
  }) {
    final sig = '$text|${style.fontSize}|${style.fontWeight}|${style.height}|$maxLines|$ellipsis|${textScaler.scale(14).toStringAsFixed(2)}|${maxW.isFinite ? maxW.round() : -1}';
    if (_measureTp != null && _measureSig == sig) {
      return _measureTp!;
    }
    _measureTp?.dispose();
    _measureSig = sig;
    _measureTp = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: maxLines,
      ellipsis: ellipsis,
      textDirection: textDirection,
      textScaler: textScaler,
    )..layout(maxWidth: maxW);
    return _measureTp!;
  }

  TextPainter _ensureShimmerPainter({
    required Rect rect,
    required int stepBucket,
    required String text,
    required TextStyle style,
    required int maxLines,
    required String? ellipsis,
    required TextDirection textDirection,
    required TextScaler textScaler,
    required double maxW,
    required Color baseColor,
    required Color hiColor,
  }) {
    final sig = '$_measureSig|$stepBucket|${baseColor.toARGB32()}|${hiColor.toARGB32()}|${rect.width.round()}';
    if (_shimmerTp != null && _shimmerSig == sig) {
      return _shimmerTp!;
    }
    final phase = stepBucket / 48.0;
    // Fixed 240px world-space sweep band so changing text length or sibling elapsed-clock
    // width NEVER jumps the shimmer highlight band horizontally mid-sweep!
    const bandPeriodPx = 240.0;
    const bandHalfW = 72.0;
    final centerPx = -bandHalfW + phase * (bandPeriodPx + bandHalfW * 2.0);
    final shaderRect = Rect.fromLTWH(centerPx - bandHalfW, 0, bandHalfW * 2.0, math.max(16.0, rect.height));
    final fgPaint = Paint()
      ..shader = LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
        colors: [baseColor, hiColor, baseColor],
        stops: const [0.0, 0.5, 1.0],
      ).createShader(shaderRect);
    final shaderStyle = TextStyle(
      inherit: style.inherit,
      fontSize: style.fontSize,
      fontWeight: style.fontWeight,
      fontStyle: style.fontStyle,
      letterSpacing: style.letterSpacing,
      wordSpacing: style.wordSpacing,
      textBaseline: style.textBaseline,
      height: style.height,
      leadingDistribution: style.leadingDistribution,
      locale: style.locale,
      fontFamily: style.fontFamily,
      fontFamilyFallback: style.fontFamilyFallback,
      fontFeatures: style.fontFeatures,
      fontVariations: style.fontVariations,
      decoration: style.decoration,
      foreground: fgPaint,
    );
    _shimmerTp?.dispose();
    _shimmerSig = sig;
    _shimmerTp = TextPainter(
      text: TextSpan(text: text, style: shaderStyle),
      maxLines: maxLines,
      ellipsis: ellipsis,
      textDirection: textDirection,
      textScaler: textScaler,
    )..layout(maxWidth: maxW);
    return _shimmerTp!;
  }
}

class _GrassBagShimmerTextPainter extends CustomPainter {
  _GrassBagShimmerTextPainter({
    required this.animation,
    required this.resolvePainter,
  }) : super(repaint: animation);

  final Animation<double> animation;
  final TextPainter Function(Rect rect, int stepBucket) resolvePainter;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    // Monotonic wall-clock bucket so mounted/updated shimmer rows share continuous phase!
    final wallPhase = (DateTime.now().millisecondsSinceEpoch % 1750) / 1750.0;
    final stepBucket = (wallPhase * 48.0).floor().clamp(0, 48);
    final tp = resolvePainter(rect, stepBucket);
    tp.paint(canvas, Offset.zero);
  }

  @override
  bool shouldRepaint(covariant _GrassBagShimmerTextPainter oldDelegate) =>
      oldDelegate.animation != animation;
}

// ---------------------------------------------------------------------------
// Canonical iOS 26 / 27 Motion Tokens, Smooth Disclosures & Micro-Morphs
// ---------------------------------------------------------------------------

/// Canonical Apple iOS 26 / WWDC25 physics, concentricity, durations, curves, and
/// reduced-motion resolver for GrassBag.
abstract final class GrassBagMotion {
  static const Duration microDuration = Duration(milliseconds: 120);
  static const Duration quickDuration = Duration(milliseconds: 170);
  static const Duration standardDuration = Duration(milliseconds: 220);
  static const Duration disclosureDuration = Duration(milliseconds: 230);
  static const Duration panelDuration = Duration(milliseconds: 270);

  static const Curve easeOut = Curves.easeOutCubic;
  static const Curve easeIn = Curves.easeInCubic;
  static const Curve easeInOut = Curves.easeInOutCubic;

  /// Non-overlapping crossfade curves for `AnimatedSwitcher` text/icon/stage transitions:
  /// outgoing child finishes fading out before the incoming child begins fading in,
  /// eliminating double-exposed text & icon ghosting (`重影`).
  static const Curve nonOverlappingInCurve = Interval(0.45, 1.0, curve: Curves.easeOutCubic);
  static const Curve nonOverlappingOutCurve = Interval(0.0, 0.45, curve: Curves.easeInCubic);

  /// Apple HIG semantic spring presets (`duration` + `bounce` model from WWDC23/25):
  /// - [smooth]: critically damped (zero overshoot) for disclosures, layout shifts, and calm settles.
  /// - [snappy]: brisk with tiny crisp bounce for selection pills, popovers, and toggles.
  /// - [bouncy]: lively bounce reserved sparingly for playful micro-delight and boundary collisions.
  /// - [interactive]: responsive low-latency spring for finger-tracked releases & gesture handoffs.
  static SpringDescription smooth({
    Duration duration = const Duration(milliseconds: 260),
  }) =>
      GlassSpring.smooth(duration: duration);

  static SpringDescription snappy({
    Duration duration = const Duration(milliseconds: 240),
  }) =>
      GlassSpring.snappy(duration: duration);

  static SpringDescription bouncy({
    Duration duration = const Duration(milliseconds: 300),
    double extraBounce = 0.14,
  }) =>
      GlassSpring.interactive(duration: duration, extraBounce: extraBounce);

  static SpringDescription interactive({
    Duration duration = const Duration(milliseconds: 220),
    double extraBounce = 0.08,
  }) =>
      GlassSpring.interactive(duration: duration, extraBounce: extraBounce);

  /// Apple HIG concentric corner radius math (`R_inner = max(minRadius, R_outer - inset)`).
  static double concentricRadius(
    double outerRadius,
    double inset, {
    double minRadius = 6.0,
  }) {
    final computed = outerRadius - inset;
    return computed < minRadius ? minRadius : computed;
  }

  /// UiUi exact physical spring helpers (`fromSettlingDuration`, `fromResponse`, `duration+bounce`)
  /// converted cleanly to Flutter [SpringDescription] for high-damping zero-sluggishness glass motion.
  static SpringDescription fromSettlingDuration(
    double settlingDurationSeconds, {
    double dampingRatio = 0.88,
    double epsilon = 0.001,
  }) =>
      UiUiSpring.fromSettlingDuration(
        settlingDurationSeconds,
        dampingRatio,
        epsilon: epsilon,
      ).toSpringDescription();

  static SpringDescription fromResponse(
    double responseSeconds, {
    double dampingRatio = 0.85,
  }) =>
      UiUiSpring.fromResponse(responseSeconds, dampingRatio).toSpringDescription();

  static SpringDescription durationBounce({
    double durationSeconds = 0.36,
    double bounce = 0.0,
  }) =>
      UiUiSpring(duration: durationSeconds, bounce: bounce).toSpringDescription();

  static final SpringDescription pressSpring =
      UiUiSpring.fromResponse(0.16, 0.92).toSpringDescription();
  static final SpringDescription releaseSpring =
      UiUiSpring.fromResponse(0.32, 0.72).toSpringDescription();
  static final SpringDescription popoverSpring =
      UiUiSpring.fromSettlingDuration(0.34, 0.86).toSpringDescription();
  static final SpringDescription sheetSpring =
      UiUiSpring.fromSettlingDuration(0.38, 0.96).toSpringDescription();
  static final SpringDescription drawerSpring =
      UiUiSpring.fromSettlingDuration(0.32, 0.96).toSpringDescription();

  /// Whether OS Reduce Motion / Disable Animations (or [GlassAccessibilityScope]) is active.
  static bool reduceMotion(BuildContext context) =>
      MediaQuery.disableAnimationsOf(context) ||
      GlassAccessibilityData.of(context).reduceMotion;

  /// Returns [reduced] (defaults to `Duration.zero`) when OS Reduce Motion is active.
  static Duration duration(
    BuildContext context,
    Duration normal, {
    Duration reduced = Duration.zero,
  }) {
    return reduceMotion(context) ? reduced : normal;
  }

  /// Change size immediately in Reduce Motion. A zero-duration AnimatedSize
  /// can notify its render object again during its own layout when text changes.
  static Widget resize(
    BuildContext context, {
    required Duration duration,
    required AlignmentGeometry alignment,
    required Widget child,
  }) {
    if (reduceMotion(context)) return child;
    return AnimatedSize(
      duration: duration,
      curve: easeOut,
      alignment: alignment,
      child: child,
    );
  }
}

/// Semantic Apple HIG haptic grammar ensuring tactile restraint and clear hierarchy:
/// - [selection]: light discrete tick for pickers, tabs, toggles, and menu scrubbing.
/// - [confirm]: crisp light impact for primary CTA commits (send, save, copy confirmation).
/// - [destructive]: distinct medium impact for irreversible/destructive commits (delete, stop, kill).
/// - [boundary]: medium impact for snap-to-detent, long-press pop-open, or rubber-band limit.
abstract final class GrassBagHaptics {
  static bool enabled = true;

  static void selection() {
    if (enabled) HapticFeedback.selectionClick();
  }

  static void confirm() {
    if (enabled) HapticFeedback.lightImpact();
  }

  static void destructive() {
    if (enabled) HapticFeedback.mediumImpact();
  }

  static void boundary() {
    if (enabled) HapticFeedback.mediumImpact();
  }
}

/// Transparent Apple HIG `>= 44×44pt` touch-target envelope preserving compact visual geometry
/// (use around dense inline icon actions, close `×` buttons, and compact pills).
class GrassBagHitTarget extends StatelessWidget {
  const GrassBagHitTarget({
    super.key,
    required this.child,
    this.minWidth = 44.0,
    this.minHeight = 44.0,
    this.alignment = Alignment.center,
  });

  final Widget child;
  final double minWidth;
  final double minHeight;
  final AlignmentGeometry alignment;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(
        minWidth: minWidth,
        minHeight: minHeight,
      ),
      child: Align(
        alignment: alignment,
        widthFactor: 1.0,
        heightFactor: 1.0,
        child: child,
      ),
    );
  }
}

/// Toggle-only smooth expand/collapse disclosure (`SizeTransition` + optional opacity/materialize).
/// Unlike `AnimatedSize`, it only animates when [expanded] changes — so dynamic live
/// children (streaming logs, thinking text, tool output) grow smoothly without
/// triggering rubber-band size re-animations!
///
/// - Driven by an interruptible critically-damped Apple `.smooth` spring (`SpringSimulation`)
///   so rapid open/close toggles preserve velocity seamlessly.
/// - Caches the last non-empty child while collapsing (`!expanded`) until `AnimationStatus.dismissed`,
///   preventing nullable banners/quotes (`x == null ? SizedBox.shrink() : Content(x)`) from snapping
///   to `0px` on frame 0 of dismissal!
/// - When [useMaterialize] is true (use for floating [GrassBagGlass] pills/banners),
///   animates via [GrassBagMaterializeTransition] instead of an `OpacityLayer` over `BackdropFilter`.
/// - Relaxes [ClipRect] once fully expanded so outer drop shadows (`BlurStyle.outer`) are never sheared.
class GrassBagSmoothDisclosure extends StatefulWidget {
  const GrassBagSmoothDisclosure({
    super.key,
    required this.expanded,
    required this.child,
    this.duration = GrassBagMotion.disclosureDuration,
    this.reverseDuration = const Duration(milliseconds: 185),
    this.axis = Axis.vertical,
    this.axisAlignment = -1.0,
    this.fade = true,
    this.useMaterialize = false,
    this.materializeTier,
  });

  final bool expanded;
  final Widget child;
  final Duration duration;
  final Duration reverseDuration;
  final Axis axis;
  final double axisAlignment;
  final bool fade;
  final bool useMaterialize;
  final GrassBagGlassTier? materializeTier;

  @override
  State<GrassBagSmoothDisclosure> createState() => _GrassBagSmoothDisclosureState();
}

class _GrassBagSmoothDisclosureState extends State<GrassBagSmoothDisclosure>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late CurvedAnimation _fadeCurve;
  bool _mountedChild = false;
  Widget? _cachedChild;

  static bool _isEmptyShrink(Widget w) =>
      w is SizedBox &&
      (w.width == null || w.width == 0) &&
      (w.height == null || w.height == 0) &&
      w.child == null;

  @override
  void initState() {
    super.initState();
    _mountedChild = widget.expanded;
    if (widget.expanded && !_isEmptyShrink(widget.child)) {
      _cachedChild = widget.child;
    }
    _ctrl = AnimationController(
      vsync: this,
      value: widget.expanded ? 1.0 : 0.0,
      duration: widget.duration,
      reverseDuration: widget.reverseDuration,
    )..addStatusListener(_onStatus);
    _fadeCurve = CurvedAnimation(
      parent: _ctrl,
      curve: const Interval(0.08, 1.0, curve: Curves.easeOut),
      reverseCurve: const Interval(0.0, 0.78, curve: Curves.easeIn),
    );
  }

  void _onStatus(AnimationStatus status) {
    if ((status == AnimationStatus.dismissed || _ctrl.value <= 0.001) &&
        !widget.expanded &&
        _mountedChild) {
      if (mounted) {
        setState(() {
          _mountedChild = false;
          _cachedChild = null;
        });
      }
    } else if (status == AnimationStatus.completed && widget.expanded) {
      if (mounted) setState(() {});
    }
  }

  void _animateSpringTo(double target, Duration dur) {
    final spring = GrassBagMotion.smooth(duration: dur);
    final sim = SpringSimulation(
      spring,
      _ctrl.value.clamp(0.0, 1.0),
      target,
      _ctrl.velocity,
      tolerance: const Tolerance(distance: 0.001, velocity: 0.001),
    );
    final ticker = target < _ctrl.value
        ? _ctrl.animateBackWith(sim)
        : _ctrl.animateWith(sim);
    ticker.whenCompleteOrCancel(() {
      if (!mounted) return;
      if (!widget.expanded && _ctrl.value <= 0.002 && _mountedChild) {
        _ctrl.value = 0.0;
        setState(() {
          _mountedChild = false;
          _cachedChild = null;
        });
      } else if (widget.expanded && _ctrl.value >= 0.998) {
        _ctrl.value = 1.0;
        setState(() {});
      }
    });
  }

  @override
  void didUpdateWidget(covariant GrassBagSmoothDisclosure oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.duration != widget.duration) {
      _ctrl.duration = widget.duration;
    }
    if (oldWidget.reverseDuration != widget.reverseDuration) {
      _ctrl.reverseDuration = widget.reverseDuration;
    }
    if (widget.expanded && !_isEmptyShrink(widget.child)) {
      _cachedChild = widget.child;
    }
    if (oldWidget.expanded != widget.expanded) {
      final reduceMotion = mounted && GrassBagMotion.reduceMotion(context);
      if (widget.expanded) {
        if (!_mountedChild) _mountedChild = true;
        if (reduceMotion) {
          _ctrl.value = 1.0;
        } else {
          _animateSpringTo(1.0, widget.duration);
        }
      } else {
        if (reduceMotion) {
          _ctrl.value = 0.0;
          _mountedChild = false;
          _cachedChild = null;
        } else {
          _animateSpringTo(0.0, widget.reverseDuration);
        }
      }
    }
  }

  @override
  void dispose() {
    _ctrl.removeStatusListener(_onStatus);
    _fadeCurve.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  final GlobalKey _contentKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    if (!_mountedChild && !widget.expanded && _ctrl.value <= 0.001) {
      return const SizedBox.shrink();
    }
    Widget content = (!widget.expanded && _isEmptyShrink(widget.child) && _cachedChild != null)
        ? _cachedChild!
        : widget.child;
    if (widget.useMaterialize) {
      content = GrassBagMaterializeTransition(
        animation: _ctrl,
        tier: widget.materializeTier ?? resolveAmbientGlassTier(context),
        alignment: widget.axis == Axis.vertical
            ? Alignment(0, widget.axisAlignment)
            : Alignment(widget.axisAlignment, 0),
        scaleFrom: 0.96,
        contentSigma: 0.0,
        child: content,
      );
    } else if (widget.fade) {
      content = AnimatedBuilder(
        animation: _fadeCurve,
        child: content,
        builder: (_, child) =>
            GrassBagControlledOpacity(opacity: _fadeCurve.value, child: child),
      );
    }
    // Place `_contentKey` OUTSIDE `GrassBagMaterializeTransition` / `AnimatedBuilder` so
    // relaxing `SizeTransition` (`ClipRect`) at rest NEVER unmounts/recreates transition state!
    final keyedContent = KeyedSubtree(
      key: _contentKey,
      child: content,
    );
    final fullyExpandedAtRest =
        widget.expanded && !_ctrl.isAnimating && _ctrl.value >= 0.999;
    if (fullyExpandedAtRest) {
      return keyedContent;
    }
    return SizeTransition(
      axis: widget.axis,
      axisAlignment: widget.axisAlignment,
      sizeFactor: _ctrl,
      child: keyedContent,
    );
  }
}

/// Crisp iOS 26 non-overlapping scale+fade morph between a copy icon and a confirmed checkmark.
class GrassBagCopyMorphIcon extends StatelessWidget {
  const GrassBagCopyMorphIcon({
    super.key,
    required this.copied,
    required this.color,
    this.copiedColor,
    this.size = 13.5,
    this.idleIcon = CupertinoIcons.doc_on_doc,
    this.copiedIcon = CupertinoIcons.checkmark_alt,
  });

  final bool copied;
  final Color color;
  final Color? copiedColor;
  final double size;
  final IconData idleIcon;
  final IconData copiedIcon;

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: GrassBagMotion.duration(context, const Duration(milliseconds: 190)),
      switchInCurve: GrassBagMotion.nonOverlappingInCurve,
      switchOutCurve: GrassBagMotion.nonOverlappingOutCurve,
      transitionBuilder: (child, anim) => FadeTransition(
        opacity: anim,
        child: ScaleTransition(
          scale: Tween<double>(begin: 0.76, end: 1.0).animate(anim),
          child: child,
        ),
      ),
      child: Icon(
        copied ? copiedIcon : idleIcon,
        key: ValueKey(copied),
        size: size,
        color: copied ? (copiedColor ?? color) : color,
      ),
    );
  }
}

/// Restrained Apple Liquid Glass pill badge identifying a non-default remote
/// agent kernel (e.g. `Hermes`) alongside host titles in switchers and details.
class GrassBagKernelBadge extends StatelessWidget {
  const GrassBagKernelBadge({
    super.key,
    required this.label,
    this.compact = false,
  });

  final String label;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final accent = t.isDark ? t.primaryHi : t.primary;
    return GrassBagFresnelGlassSurface(
      isPill: true,
      innerWell: true,
      paintTopSheen: false,
      tintColor: accent.withValues(alpha: t.isDark ? 0.22 : 0.12),
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 6.0 : 7.0,
        vertical: compact ? 1.5 : 2.0,
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.fade,
        softWrap: false,
        style: TextStyle(
          fontSize: compact ? 9.8 : 10.5,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.15,
          height: 1.15,
          color: accent,
        ),
      ),
    );
  }
}
