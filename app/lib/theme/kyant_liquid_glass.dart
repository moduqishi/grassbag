import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb, listEquals, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:flutter/services.dart';

import 'android_glass_tuning.dart';
import 'grassbag_theme.dart';
import 'uiui_glass_motion.dart';

/// Marks a subtree as residing inside a live [KyantLiquidGlass] surface so nested controls
/// (search bars, secondary buttons, embedded cards) obey Apple HIG Rule 2 (zero double-blurred
/// glass-on-glass) while still allowing zero-blur lifted droplets (`KyantLiquidSwitch`,
/// `KyantLiquidSlider`, `KyantLiquidSegmentedControl`) to refract tracks cleanly!
class KyantGlassAncestorScope extends InheritedWidget {
  const KyantGlassAncestorScope({
    super.key,
    required super.child,
  });

  static bool isInside(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<KyantGlassAncestorScope>() != null;

  @override
  bool updateShouldNotify(covariant KyantGlassAncestorScope oldWidget) => false;
}

/// Highlight shader style matching Kyant0 `HighlightStyle.kt`.
enum KyantHighlightKind {
  none(-1.0),
  defaultSpecular(0.0),
  ambient(1.0),
  plain(2.0);

  const KyantHighlightKind(this.shaderValue);
  final double shaderValue;
}

/// Complete optical configuration matching Kyant0 `AndroidLiquidGlass` `drawBackdrop` pipeline:
/// `colorControls/vibrancy -> blur -> lens(refractionHeight, refractionAmount, depthEffect, chromaticAberration) -> tint/surface -> innerShadow -> highlight -> shadow`.
@immutable
class KyantLiquidGlassStyle {
  const KyantLiquidGlassStyle({
    this.regularSamples = 0,
    this.diffusion,
    this.blurRadius = 1.4,
    this.refractionHeight = 14.0,
    this.refractionAmount = 26.0,
    this.depthEffect = true,
    this.chromaticAberration = 0.0,
    this.brightness = 0.0,
    this.contrast = 1.03,
    this.saturation = 1.65,
    this.surfaceColor = Colors.transparent,
    this.tintColor = Colors.transparent,
    this.highlightKind = KyantHighlightKind.defaultSpecular,
    this.highlightAlpha = 0.72,
    this.highlightAngleDeg = 45.0,
    this.highlightFalloff = 1.2,
    this.highlightWidth = 0.90,
    this.highlightBlur = 0.30,
    this.innerShadowRadius = 0.0,
    this.innerShadowAlpha = 0.0,
    this.ambientEdgeDarken = 0.0,
    this.specularSheen = 0.62,
    this.shadows = const <BoxShadow>[],
  }) : assert(regularSamples == 0 || regularSamples == 8 || regularSamples == 16);

  /// Maximum outer taps. The active shader cost is [regularBodyReads].
  /// Zero selects a non-Regular material, not a center-only Regular lens.
  final int regularSamples;

  /// Only neutral Regular surfaces and pre-blurred text panels opt in.
  /// Clear media, tinted actions and nested lenses keep this null.
  final double? diffusion;

  /// Total reads for a fully covered, flat Regular pixel, including its
  /// original texel. Zero denotes a different material. Use the extra field
  /// only when the user explicitly asks for more than standard softening.
  int get regularBodyReads {
    if (regularSamples == 0) return 0;
    final strength = diffusion ?? 0.5;
    if (strength > 0.5) return 1 + regularSamples;
    if (strength == 0) return 1;
    return 5;
  }

  /// No fallback blur pass on normal or clear controls. Match the large
  /// scatter range only when requested, without changing the widget tree.
  double get fallbackBlurRadius => regularSamples == 0
      ? blurRadius
      : blurRadius * ((diffusion ?? 0.5) * 2 - 1).clamp(0.0, 1.0);

  /// Zero marks non-adaptive Clear / custom materials. Cap the *baseline*
  /// first so the upper half of the slider still works on 36dp circles.
  double regularFieldRadius(double halfExtent) {
    if (diffusion == null && regularSamples == 0) return 0.0;
    return math.min(10.0, halfExtent * 0.5) * (0.60 + 0.80 * (diffusion ?? 0.5));
  }

  final double blurRadius;
  final double refractionHeight;
  final double refractionAmount;
  final bool depthEffect;
  final double chromaticAberration;
  final double brightness;
  final double contrast;
  final double saturation;
  final Color surfaceColor;
  final Color tintColor;
  final KyantHighlightKind highlightKind;
  final double highlightAlpha;
  final double highlightAngleDeg;
  final double highlightFalloff;
  final double highlightWidth;
  final double highlightBlur;
  final double innerShadowRadius;
  final double innerShadowAlpha;
  final double ambientEdgeDarken;
  final double specularSheen;
  final List<BoxShadow> shadows;

  KyantLiquidGlassStyle copyWith({
    int? regularSamples,
    double? diffusion,
    double? blurRadius,
    double? refractionHeight,
    double? refractionAmount,
    bool? depthEffect,
    double? chromaticAberration,
    double? brightness,
    double? contrast,
    double? saturation,
    Color? surfaceColor,
    Color? tintColor,
    KyantHighlightKind? highlightKind,
    double? highlightAlpha,
    double? highlightAngleDeg,
    double? highlightFalloff,
    double? highlightWidth,
    double? highlightBlur,
    double? innerShadowRadius,
    double? innerShadowAlpha,
    double? ambientEdgeDarken,
    double? specularSheen,
    List<BoxShadow>? shadows,
  }) {
    return KyantLiquidGlassStyle(
      regularSamples: regularSamples ?? this.regularSamples,
      diffusion: diffusion ?? this.diffusion,
      blurRadius: blurRadius ?? this.blurRadius,
      refractionHeight: refractionHeight ?? this.refractionHeight,
      refractionAmount: refractionAmount ?? this.refractionAmount,
      depthEffect: depthEffect ?? this.depthEffect,
      chromaticAberration: chromaticAberration ?? this.chromaticAberration,
      brightness: brightness ?? this.brightness,
      contrast: contrast ?? this.contrast,
      saturation: saturation ?? this.saturation,
      surfaceColor: surfaceColor ?? this.surfaceColor,
      tintColor: tintColor ?? this.tintColor,
      highlightKind: highlightKind ?? this.highlightKind,
      highlightAlpha: highlightAlpha ?? this.highlightAlpha,
      highlightAngleDeg: highlightAngleDeg ?? this.highlightAngleDeg,
      highlightFalloff: highlightFalloff ?? this.highlightFalloff,
      highlightWidth: highlightWidth ?? this.highlightWidth,
      highlightBlur: highlightBlur ?? this.highlightBlur,
      innerShadowRadius: innerShadowRadius ?? this.innerShadowRadius,
      innerShadowAlpha: innerShadowAlpha ?? this.innerShadowAlpha,
      ambientEdgeDarken: ambientEdgeDarken ?? this.ambientEdgeDarken,
      specularSheen: specularSheen ?? this.specularSheen,
      shadows: shadows ?? this.shadows,
    );
  }

  /// Apply once to the component recipe, before choosing Impeller or the
  /// fallback. The 0.78..1.22 blur multiplier keeps the largest Regular control
  /// below and the smallest panel above the 3.2dp pass threshold. No setting
  /// can increase texture taps or turn on dispersion.
  KyantLiquidGlassStyle tuned(AndroidGlassTuning tuning) {
    if (tuning == AndroidGlassTuning.defaults || refractionHeight <= 0) return this;
    final classic = tuning.profile == AndroidGlassProfile.ios26;
    // WWDC26 describes stronger diffusion, a darker edge and a brighter
    // specular return. These ratios are GrassBag's calibration, not Apple API.
    final scatter = tuning.diffusion * (classic ? 0.78 : 1.0);
    final delta = diffusion == null ? 0.0 : scatter - 0.5;
    final tint = diffusion == null ? 0.0 : tuning.effectiveTint - 0.5;
    final gain = (tuning.highlights <= 0.5
        ? 2.0 * tuning.highlights
        : 1.0 + (tuning.highlights - 0.5) * 0.9) * (classic ? 0.76 : 1.0);
    if (delta == 0 && tint == 0 && gain == 1) return this;
    return copyWith(
      diffusion: diffusion == null ? null : scatter,
      blurRadius: blurRadius * (1.0 + delta * 0.44),
      surfaceColor: tint == 0
          ? surfaceColor
          : surfaceColor.withValues(
              alpha: (surfaceColor.a + tint * (regularSamples > 0 ? 0.28 : 0.22))
                  .clamp(0.0, 1.0),
            ),
      ambientEdgeDarken: ambientEdgeDarken * (classic ? 0.55 : 1.0),
      highlightAlpha: (highlightAlpha * gain).clamp(0.0, 1.0),
      specularSheen: (specularSheen * gain).clamp(0.0, 1.0),
    );
  }

  static double _scaleChromatic(
    double opticalStrength,
    double atDefault,
    double atMax, {
    bool reduceDispersion = false,
  }) {
    final s = opticalStrength.clamp(0.0, 1.0);
    if (s <= 0.001) return 0.0;
    final raw = s <= 0.50
        ? atDefault * (s / 0.50)
        : atDefault + (atMax - atDefault) * ((s - 0.50) / 0.50);
    // When thermal relief level >= 1 (MODERATE / Power Save), cap chromaticAberration <= 0.38
    // so the shader stays on the fast 3-channel bilinear prism instead of 7-band spectral dispersion.
    return reduceDispersion ? math.min(raw, 0.38) : raw;
  }

  /// Neutral toolbar controls opt into Regular. Tinted actions, media
  /// overlays and controls with a custom surface keep the clear recipe:
  /// - Standalone (`insideGlass == false`): `vibrancy + 1.15dp single-pass bokeh (0 extra BackdropFilter!) +
  ///   curved SDF bevel lens(11..18dp, 20..36dp, depthEffect=true) + 3-channel bilinear prism + Highlight.Default`.
  /// - Nested inside glass drawer/sheet (`insideGlass == true`): `blurRadius: 0.0` and `saturation: 1.08`
  ///   so nested buttons refract cleanly without double-blurring or oversaturating!
  static KyantLiquidGlassStyle button(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    Color? tint,
    Color? surfaceColor,
    bool elevated = false,
    bool insideGlass = false,
    bool regular = false,
    bool clear = false,
    bool textBackdropBlur = false,
    double opticalStrength = 0.50,
    bool reduceDispersion = false,
  }) {
    final isFrosted = tier == GrassBagGlassTier.frosted || kIsWeb;
    final s = opticalStrength.clamp(0.0, 1.0);
    final hasTint = tint != null && tint.a > 0.001;
    if (regular && !isFrosted && !insideGlass && !hasTint && surfaceColor == null) {
      return chrome(
        t,
        tier,
        elevated: elevated,
        textBackdropBlur: textBackdropBlur,
        opticalStrength: s,
        reduceDispersion: reduceDispersion,
      );
    }
    final resolvedSurface = surfaceColor ??
        (hasTint
            ? Colors.transparent
            : (t.isDark
                ? (isFrosted
                    ? const Color(0xFF161C26).withValues(alpha: 0.44)
                    : Colors.white.withValues(alpha: insideGlass ? 0.08 : 0.055))
                : (isFrosted
                    ? const Color(0xFFFAFAFA).withValues(alpha: 0.58)
                    : Colors.white.withValues(alpha: insideGlass ? 0.18 : 0.16))));
    return KyantLiquidGlassStyle(
      blurRadius: isFrosted ? (insideGlass ? 0.0 : 8.0) : (insideGlass || clear ? 0.0 : 1.15),
      refractionHeight: isFrosted ? 0.0 : (insideGlass ? (10.5 + 4.0 * s) : (12.0 + 7.5 * s)),
      refractionAmount: isFrosted ? 0.0 : (insideGlass ? (18.0 + 9.0 * s) : (22.0 + 17.0 * s)),
      depthEffect: !isFrosted,
      chromaticAberration: (isFrosted || insideGlass)
          ? 0.0
          : _scaleChromatic(s, 0.22, 0.38, reduceDispersion: reduceDispersion),
      brightness: (!t.isDark && !isFrosted && !hasTint && !insideGlass) ? 0.02 : 0.0,
      contrast: (isFrosted || insideGlass) ? 1.02 : 1.04,
      saturation: isFrosted
          ? 1.12
          : (insideGlass ? 1.08 : (t.isDark ? 1.56 : 1.62)),
      surfaceColor: resolvedSurface,
      tintColor: hasTint ? tint.withValues(alpha: t.isDark ? 0.62 : 0.68) : Colors.transparent,
      highlightKind: KyantHighlightKind.defaultSpecular,
      highlightAlpha: hasTint
          ? (t.isDark ? 0.82 : 0.92)
          : (t.isDark ? 0.82 : 0.94),
      highlightAngleDeg: 45.0,
      highlightFalloff: 1.08,
      highlightWidth: 0.98,
      highlightBlur: 0.28,
      ambientEdgeDarken: (!t.isDark && !hasTint) ? (insideGlass ? 0.06 : 0.075) : 0.0,
      specularSheen: isFrosted ? 0.22 : (hasTint ? 0.84 : (t.isDark ? 0.76 : 0.84)),
      shadows: [
        BoxShadow(
          color: hasTint
              ? tint.withValues(alpha: t.isDark ? 0.28 : 0.22)
              : Colors.black.withValues(alpha: t.isDark ? (elevated ? 0.28 : 0.18) : (elevated ? 0.095 : 0.055)),
          blurRadius: elevated ? 16.0 : 12.0,
          offset: Offset(0, elevated ? 5.0 : 3.5),
        ),
      ],
    );
  }

  /// Ultra-fast zero-blur single-pass Kyant0 lens for controls nested inside an already-blurred
  /// glass container (floating composer `+` / Model / Send orbs, drawer search bar & footer orbs,
  /// active filter chips): 1-tap interior + curved edge refraction, ZERO saturation doubling!
  static KyantLiquidGlassStyle nestedControl(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    Color? tint,
    Color? surfaceColor,
    bool subtleShadow = true,
    double opticalStrength = 0.50,
  }) {
    final isFrosted = tier == GrassBagGlassTier.frosted || kIsWeb;
    final s = opticalStrength.clamp(0.0, 1.0);
    final hasTint = tint != null && tint.a > 0.001;
    final resolvedSurface = surfaceColor ??
        (hasTint
            ? Colors.transparent
            : (t.isDark
                ? Colors.white.withValues(alpha: 0.09)
                : Colors.white.withValues(alpha: 0.26)));
    return KyantLiquidGlassStyle(
      blurRadius: 0.0,
      refractionHeight: isFrosted ? 0.0 : (8.5 + 3.5 * s),
      refractionAmount: isFrosted ? 0.0 : (14.0 + 8.0 * s),
      depthEffect: !isFrosted,
      chromaticAberration: 0.0,
      brightness: 0.0,
      contrast: 1.02,
      saturation: 1.06,
      surfaceColor: resolvedSurface,
      tintColor: hasTint ? tint.withValues(alpha: t.isDark ? 0.70 : 0.76) : Colors.transparent,
      highlightKind: KyantHighlightKind.defaultSpecular,
      highlightAlpha: hasTint
          ? (t.isDark ? 0.68 : 0.84)
          : (t.isDark ? 0.52 : 0.80),
      highlightAngleDeg: 45.0,
      highlightFalloff: 1.22,
      highlightWidth: 0.84,
      highlightBlur: 0.26,
      ambientEdgeDarken: (!t.isDark && !hasTint) ? 0.11 : 0.0,
      specularSheen: isFrosted ? 0.18 : (hasTint ? 0.66 : (t.isDark ? 0.44 : 0.52)),
      shadows: subtleShadow
          ? [
              BoxShadow(
                color: hasTint
                    ? tint.withValues(alpha: t.isDark ? 0.28 : 0.22)
                    : Colors.black.withValues(alpha: t.isDark ? 0.16 : 0.055),
                blurRadius: hasTint ? 10.0 : 7.0,
                offset: const Offset(0, 2.5),
              ),
            ]
          : const [],
    );
  }

  /// Untinted persistent controls use Regular. Media, tinted surfaces and
  /// transient lenses keep their clear optics. Both paths use one backdrop.
  ///
  /// When [textBackdropBlur] is `true` (floating navigation title bars, top chrome orbs,
  /// and floating text composer bars where scrolling text passes directly underneath),
  /// enables Apple HIG Regular + UiUi `GlassMaterialProvider.cpp` `resolveRegular`
  /// `blurRadius = 5.2pt` Gaussian bokeh + adaptive luminance backing (`alpha 0.84/0.85`)
  /// so underlying sharp glyphs dissolve smoothly while preserving curved bevel refraction
  /// and crisp Key+Fill specular catchlights.
  static KyantLiquidGlassStyle chrome(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    bool elevated = false,
    bool clear = false,
    bool textBackdropBlur = false,
    Color? tintColor,
    double opticalStrength = 0.50,
    bool reduceDispersion = false,
  }) {
    final isFrosted = tier == GrassBagGlassTier.frosted || kIsWeb;
    final s = opticalStrength.clamp(0.0, 1.0);
    final hasTint = tintColor != null && tintColor.a > 0.001;
    if (!clear && !isFrosted && !hasTint) {
      // Calibrated to UiUi GlassMaterialProvider Regular recipe: calm body over text
      // with authentic curved bevel refraction (`min(m/4, 20)` / `min(m/2, 60)`) and
      // crisp Key+Fill specular rim catchlights!
      return KyantLiquidGlassStyle(
        regularSamples: reduceDispersion ? 8 : 16,
        diffusion: 0.5,
        blurRadius: textBackdropBlur ? 5.2 : (elevated ? 2.4 : 1.5),
        refractionHeight: (elevated ? 7.28 : 6.24) + 4.16 * s,
        refractionAmount: (elevated ? 12.96 : 10.80) + 9.72 * s,
        depthEffect: false,
        chromaticAberration: reduceDispersion ? 0.0 : math.max(0.0, s - 0.5) * 0.16,
        contrast: 1.0,
        // UiUi GlassMaterialProvider faceSaturation (dark=1.3, light=1.2) keeps colors vibrant.
        saturation: t.isDark ? 1.30 : 1.20,
        surfaceColor: textBackdropBlur
            ? (t.isDark
                ? const Color(0xFF283244).withValues(alpha: 0.85)
                : const Color(0xFFFAFBFD).withValues(alpha: 0.84))
            : (t.isDark
                ? const Color(0xFF343E52).withValues(alpha: 0.76)
                : const Color(0xFFF8F9FC).withValues(alpha: 0.76)),
        highlightAlpha: t.isDark ? 0.142 : 0.148,
        highlightFalloff: 1.08,
        highlightWidth: 0.98,
        highlightBlur: 0.28,
        ambientEdgeDarken: t.isDark ? 0.05 : 0.085,
        specularSheen: t.isDark ? 0.54 : 0.58,
        shadows: [
          BoxShadow(
            color: Colors.black.withValues(
              alpha: t.isDark ? (elevated ? 0.28 : 0.19) : (elevated ? 0.09 : 0.05),
            ),
            blurRadius: elevated ? 18.0 : 12.0,
            offset: Offset(0, elevated ? 4.5 : 3.0),
          ),
        ],
      );
    }
    final surface = hasTint
        ? tintColor
        : (t.isDark
            ? (isFrosted
                ? const Color(0xFF141820).withValues(alpha: elevated ? 0.52 : 0.42)
                : const Color(0xFF101622).withValues(alpha: clear ? 0.08 : (elevated ? 0.20 : 0.11)))
            : (isFrosted
                ? const Color(0xFFFAFAFA).withValues(alpha: elevated ? 0.66 : 0.56)
                : Colors.white.withValues(alpha: clear ? 0.10 : (elevated ? 0.20 : 0.14))));
    return KyantLiquidGlassStyle(
      blurRadius: isFrosted ? 10.0 : (clear ? 0.0 : (elevated ? 2.4 : 1.5)),
      refractionHeight: isFrosted ? 0.0 : ((elevated ? 15.0 : 13.0) + 8.0 * s),
      refractionAmount: isFrosted ? 0.0 : ((elevated ? 26.0 : 22.0) + 18.0 * s),
      depthEffect: !isFrosted,
      chromaticAberration: isFrosted
          ? 0.0
          : _scaleChromatic(s, 0.20, 0.36, reduceDispersion: reduceDispersion),
      brightness: (!t.isDark && !isFrosted) ? 0.02 : 0.0,
      contrast: isFrosted ? 1.0 : 1.04,
      saturation: isFrosted ? 1.15 : (t.isDark ? 1.48 : 1.54),
      surfaceColor: surface,
      highlightKind: KyantHighlightKind.defaultSpecular,
      highlightAlpha: t.isDark ? 0.84 : 0.94,
      highlightAngleDeg: 45.0,
      highlightFalloff: 1.08,
      highlightWidth: 0.98,
      highlightBlur: 0.28,
      ambientEdgeDarken: t.isDark ? 0.0 : 0.075,
      specularSheen: isFrosted ? 0.22 : (t.isDark ? 0.76 : 0.82),
      shadows: [
        BoxShadow(
          color: Colors.black.withValues(
            alpha: t.isDark ? (elevated ? 0.32 : 0.22) : (elevated ? 0.10 : 0.065),
          ),
          blurRadius: elevated ? 20.0 : 14.0,
          offset: Offset(0, elevated ? 5.5 : 3.5),
        ),
      ],
    );
  }

  /// Larger overlays reuse the existing separable blur with a denser veil.
  /// No per-pixel Regular sampling loop is needed across a full drawer.
  static KyantLiquidGlassStyle sheet(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    bool isDialog = false,
    Color? tintColor,
    double opticalStrength = 0.50,
    bool reduceDispersion = false,
  }) {
    final isFrosted = tier == GrassBagGlassTier.frosted || kIsWeb;
    final s = opticalStrength.clamp(0.0, 1.0);
    final hasTint = tintColor != null && tintColor.a > 0.001;
    final neutral = !isFrosted && !hasTint;
    final height = (isDialog ? 18.0 : 16.0) + 8.0 * s;
    final amount = (isDialog ? 32.0 : 28.0) + 18.0 * s;
    final surface = hasTint
        ? tintColor
        : (t.isDark
            ? (isFrosted ? const Color(0xFF131A26) : const Color(0xFF222C3F)).withValues(
                alpha: isFrosted ? 0.58 : (isDialog ? 0.62 : 0.52),
              )
            : Colors.white.withValues(
                alpha: isFrosted ? 0.70 : (isDialog ? 0.58 : 0.51),
              ));
    return KyantLiquidGlassStyle(
      diffusion: neutral ? 0.5 : null,
      blurRadius: isFrosted ? 12.0 : (isDialog ? 5.2 : 4.4),
      refractionHeight: isFrosted ? 0.0 : height * (neutral ? 0.80 : 1.0),
      refractionAmount: isFrosted ? 0.0 : amount * (neutral ? 0.82 : 1.0),
      depthEffect: !isFrosted && !neutral,
      chromaticAberration: isFrosted
          ? 0.0
          : (neutral
              ? (reduceDispersion ? 0.0 : math.max(0.0, s - 0.5) * 0.14)
              : _scaleChromatic(s, 0.16, 0.36, reduceDispersion: reduceDispersion)),
      brightness: hasTint && !t.isDark && !isFrosted ? (isDialog ? 0.04 : 0.025) : 0.0,
      contrast: isFrosted ? 1.0 : 1.035,
      saturation: isFrosted ? 1.12 : (neutral ? (t.isDark ? 1.34 : 1.26) : (t.isDark ? 1.52 : 1.60)),
      surfaceColor: surface,
      highlightKind: KyantHighlightKind.defaultSpecular,
      highlightAlpha: neutral ? (t.isDark ? 0.60 : 0.72) : (t.isDark ? 0.74 : 0.90),
      highlightAngleDeg: 45.0,
      highlightFalloff: 1.08,
      highlightWidth: 1.0,
      highlightBlur: 0.30,
      ambientEdgeDarken: t.isDark ? 0.0 : 0.068,
      specularSheen: isFrosted ? 0.18 : (neutral ? (t.isDark ? 0.58 : 0.64) : (t.isDark ? 0.64 : 0.70)),
      shadows: [
        BoxShadow(
          color: Colors.black.withValues(alpha: t.isDark ? 0.40 : 0.12),
          blurRadius: isDialog ? 26.0 : 22.0,
          offset: Offset(0, isDialog ? 9.0 : 7.0),
        ),
      ],
    );
  }

  /// Single-pass Kyant0 `LiquidBottomTabs` / `LiquidSegmentedControl` outer capsule track recipe.
  static KyantLiquidGlassStyle segmentedTrack(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    double opticalStrength = 0.50,
  }) {
    final isFrosted = tier == GrassBagGlassTier.frosted || kIsWeb;
    final s = opticalStrength.clamp(0.0, 1.0);
    return KyantLiquidGlassStyle(
      blurRadius: isFrosted ? 8.0 : 1.6,
      refractionHeight: isFrosted ? 0.0 : (9.0 + 4.0 * s),
      refractionAmount: isFrosted ? 0.0 : (15.0 + 8.0 * s),
      depthEffect: false,
      chromaticAberration: 0.0,
      saturation: isFrosted ? 1.1 : 1.52,
      surfaceColor: t.isDark
          ? Colors.white.withValues(alpha: isFrosted ? 0.12 : 0.08)
          : Colors.white.withValues(alpha: isFrosted ? 0.46 : 0.24),
      highlightKind: KyantHighlightKind.defaultSpecular,
      highlightAlpha: t.isDark ? 0.44 : 0.72,
      highlightAngleDeg: 45.0,
      highlightFalloff: 1.32,
      highlightWidth: 0.74,
      highlightBlur: 0.25,
      ambientEdgeDarken: t.isDark ? 0.0 : 0.10,
      specularSheen: isFrosted ? 0.15 : 0.46,
      shadows: const [],
    );
  }

  /// Transient magnifying liquid-glass droplet recipe matching Kyant0 `LiquidToggle.kt`,
  /// `LiquidSlider.kt`, and `LiquidBottomTabs.kt`:
  /// - Zero blur (100% single-pass crystal clarity!)
  /// - Melts from solid white pill (`pressProgress == 0`) into a 7-band chromatic magnifying lens
  ///   refracting the live track/labels underneath (`pressProgress -> 1`)!
  static KyantLiquidGlassStyle liftedLens(
    GrassBagTokens t, {
    required double pressProgress,
    double baseRefractionHeight = 9.0,
    double baseRefractionAmount = 16.0,
    double opticalStrength = 0.50,
    bool reduceDispersion = false,
    bool meltWhiteSurface = true,
    KyantHighlightKind highlightKind = KyantHighlightKind.ambient,
  }) {
    final p = pressProgress.clamp(0.0, 1.0);
    final s = opticalStrength.clamp(0.0, 1.0);
    final chromatic = _scaleChromatic(
      s,
      0.66,
      1.0,
      reduceDispersion: reduceDispersion,
    );
    return KyantLiquidGlassStyle(
      blurRadius: 0.0,
      refractionHeight: (baseRefractionHeight * (0.95 + 0.35 * s)) * p,
      refractionAmount: (baseRefractionAmount * (1.05 + 0.45 * s)) * p,
      depthEffect: true,
      chromaticAberration: chromatic * p,
      brightness: !t.isDark ? 0.025 * p : 0.0,
      contrast: 1.0 + 0.05 * p,
      saturation: 1.0 + 0.42 * p,
      surfaceColor: meltWhiteSurface
          ? Colors.white.withValues(alpha: (1.0 - p * 0.97).clamp(0.03, 1.0))
          : Colors.white.withValues(alpha: (t.isDark ? 0.05 : 0.07) * p),
      highlightKind: highlightKind,
      highlightAlpha: (highlightKind == KyantHighlightKind.ambient
              ? (t.isDark ? 0.78 : 0.88)
              : (t.isDark ? 0.86 : 0.96)) *
          p,
      highlightAngleDeg: 45.0,
      highlightFalloff: 1.0,
      highlightWidth: 0.88,
      highlightBlur: 0.24,
      innerShadowRadius: 3.5 * p,
      innerShadowAlpha: 0.65 * p,
      ambientEdgeDarken: (!t.isDark ? 0.08 : 0.0) * p,
      specularSheen: 0.90 * p,
      shadows: [
        BoxShadow(
          color: Colors.black.withValues(alpha: t.isDark ? (0.28 * p + 0.14) : (0.12 * p + 0.06)),
          blurRadius: 5.0 + 9.0 * p,
          offset: Offset(0, 1.0 + 3.0 * p),
        ),
      ],
    );
  }

  /// Kyant0 `GlassPlayground` crystal prism lens showcase recipe (ultra-clear, vivid 7-band corner dispersion!).
  static KyantLiquidGlassStyle prismShowcase(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    double blurRadius = 0.0,
    double refractionHeight = 20.0,
    double refractionAmount = 36.0,
    double chromaticAberration = 1.0,
    bool depthEffect = true,
    bool reduceDispersion = false,
  }) {
    final isFrosted = tier == GrassBagGlassTier.frosted || kIsWeb;
    final resolvedChromatic =
        reduceDispersion ? math.min(chromaticAberration, 0.38) : chromaticAberration;
    return KyantLiquidGlassStyle(
      blurRadius: isFrosted ? 8.0 : blurRadius,
      refractionHeight: isFrosted ? 0.0 : refractionHeight,
      refractionAmount: isFrosted ? 0.0 : refractionAmount,
      depthEffect: !isFrosted && depthEffect,
      chromaticAberration: isFrosted ? 0.0 : resolvedChromatic,
      contrast: isFrosted ? 1.0 : 1.045,
      saturation: isFrosted ? 1.15 : 1.74,
      surfaceColor: t.isDark
          ? Colors.white.withValues(alpha: isFrosted ? 0.12 : 0.03)
          : Colors.white.withValues(alpha: isFrosted ? 0.40 : 0.06),
      highlightKind: KyantHighlightKind.defaultSpecular,
      highlightAlpha: t.isDark ? 0.74 : 0.94,
      highlightAngleDeg: 45.0,
      highlightFalloff: 1.12,
      highlightWidth: 0.96,
      highlightBlur: 0.30,
      innerShadowRadius: isFrosted ? 0.0 : 4.0,
      innerShadowAlpha: isFrosted ? 0.0 : 0.52,
      ambientEdgeDarken: t.isDark ? 0.0 : 0.10,
      specularSheen: isFrosted ? 0.20 : 0.88,
      shadows: [
        BoxShadow(
          color: Colors.black.withValues(alpha: t.isDark ? 0.28 : 0.10),
          blurRadius: 18.0,
          offset: const Offset(0, 5.5),
        ),
      ],
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is KyantLiquidGlassStyle &&
        other.regularSamples == regularSamples &&
        other.diffusion == diffusion &&
        other.blurRadius == blurRadius &&
        other.refractionHeight == refractionHeight &&
        other.refractionAmount == refractionAmount &&
        other.depthEffect == depthEffect &&
        other.chromaticAberration == chromaticAberration &&
        other.brightness == brightness &&
        other.contrast == contrast &&
        other.saturation == saturation &&
        other.surfaceColor == surfaceColor &&
        other.tintColor == tintColor &&
        other.highlightKind == highlightKind &&
        other.highlightAlpha == highlightAlpha &&
        other.highlightAngleDeg == highlightAngleDeg &&
        other.highlightFalloff == highlightFalloff &&
        other.highlightWidth == highlightWidth &&
        other.highlightBlur == highlightBlur &&
        other.innerShadowRadius == innerShadowRadius &&
        other.innerShadowAlpha == innerShadowAlpha &&
        other.ambientEdgeDarken == ambientEdgeDarken &&
        other.specularSheen == specularSheen &&
        listEquals(other.shadows, shadows);
  }

  @override
  int get hashCode => Object.hashAll([
        regularSamples,
        diffusion,
        blurRadius,
        refractionHeight,
        refractionAmount,
        depthEffect,
        chromaticAberration,
        brightness,
        contrast,
        saturation,
        surfaceColor,
        tintColor,
        highlightKind,
        highlightAlpha,
        highlightAngleDeg,
        highlightFalloff,
        highlightWidth,
        highlightBlur,
        innerShadowRadius,
        innerShadowAlpha,
        ambientEdgeDarken,
        specularSheen,
        Object.hashAll(shadows),
      ]);
}

/// Singleton preloader for `shaders/kyant_liquid_glass.frag`.
class KyantLiquidGlassEngine {
  static const String shaderAssetPath = 'shaders/kyant_liquid_glass.frag';

  static ui.FragmentProgram? _program;
  static Future<void>? _loading;
  static bool _failed = false;
  static final ChangeNotifier _readyNotifier = ChangeNotifier();

  static ui.FragmentProgram? get program => _program;
  static Listenable get readyListenable => _readyNotifier;
  static bool get isSupported => !kIsWeb && ui.ImageFilter.isShaderFilterSupported;

  static Future<void> warmUp() {
    if (_program != null || _failed || !isSupported) {
      return Future<void>.value();
    }
    return _loading ??= _loadInternal();
  }

  static Future<void> _loadInternal() async {
    try {
      final prog = await ui.FragmentProgram.fromAsset(shaderAssetPath);
      _program = prog;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      _readyNotifier.notifyListeners();
    } catch (_) {
      _failed = true;
    } finally {
      _loading = null;
    }
  }
}

/// Core Flutter Impeller Liquid Glass surface replicating Kyant0 `AndroidLiquidGlass`.
///
/// Architecture highlights:
/// - Runs `BackdropFilterLayer(ImageFilter.blur)` (when `blurRadius > 0`) followed by
///   `BackdropFilterLayer(ImageFilter.shader(kyant_liquid_glass.frag))` with an EMPTY child painter,
///   then paints [child] directly on top in the enclosing pass — so nested Kyant0 Liquid Glass
///   controls (Slider thumbs, Toggle thumbs, SegmentedControl lenses, LiquidButtons inside sheets)
///   sample the live rendered sheet & colored tracks directly with ZERO black-box bugs!
/// - Uses a lightweight `KyantTransformTrackingLayer` (`addToScene`) to recompute exact screen-space
///   `uBoxBounds` and `uCornerRadii` during scroll, drag, and spring-scale frames with ZERO 1-frame lag!
/// - Gracefully degrades to crisp frosted/solid Canvas rendering on `kIsWeb` and headless `flutter test`.
class KyantLiquidGlass extends StatefulWidget {
  const KyantLiquidGlass({
    super.key,
    required this.child,
    required this.style,
    this.borderRadius = BorderRadius.zero,
    this.isCapsule = false,
    this.isCircle = false,
    this.visibility = 1.0,
    this.pressPos = Offset.zero,
    this.pressIntensity = 0.0,
    this.enabled = true,
    this.clipBehavior = Clip.none,
    this.markAsGlassAncestor = true,
  });

  final Widget child;
  final KyantLiquidGlassStyle style;
  final BorderRadius borderRadius;
  final bool isCapsule;
  final bool isCircle;
  final double visibility;
  final Offset pressPos;
  final double pressIntensity;
  final bool enabled;
  final Clip clipBehavior;
  final bool markAsGlassAncestor;

  /// Resolves the logical view-space transform for [target] using the exact
  /// path executed by `_RenderKyantLiquidGlass` (`RenderObject.getTransformTo(null)`).
  ///
  /// Importantly, Flutter's `getTransformTo(null)` stops before `RenderView`
  /// so `RenderView._rootTransform` (`devicePixelRatio` scaling) is NEVER
  /// applied twice when uniforms multiply logical coordinates by `_dpr`.
  @visibleForTesting
  static Matrix4 debugResolveLogicalTransform(RenderObject target) =>
      _RenderKyantLiquidGlass._resolveLogicalTransform(target);

  /// Resolves the enclosing Impeller offscreen subpass bounds (or root physical
  /// viewport bounds) using the exact path executed by `_RenderKyantLiquidGlass`.
  @visibleForTesting
  static Rect debugResolvePassPhysical(
    RenderObject target, {
    required double devicePixelRatio,
    required Size rootPhysicalSize,
  }) =>
      _RenderKyantLiquidGlass._resolvePassPhysicalFor(
        target,
        devicePixelRatio,
        rootPhysicalSize,
      );

  /// Computes the exact 48 physical-pixel fragment shader uniforms that
  /// `_RenderKyantLiquidGlass` writes for [renderBox] at [devicePixelRatio].
  @visibleForTesting
  static Float64List debugComputeShaderUniforms({
    required RenderBox renderBox,
    required KyantLiquidGlassStyle style,
    required BorderRadius borderRadius,
    bool isCapsule = false,
    bool isCircle = false,
    bool isDark = false,
    required double devicePixelRatio,
    required Size rootPhysicalSize,
    double visibility = 1.0,
    Offset pressPos = Offset.zero,
    double pressIntensity = 0.0,
  }) {
    final transform = _RenderKyantLiquidGlass._resolveLogicalTransform(renderBox);
    final passPhysical = _RenderKyantLiquidGlass._resolvePassPhysicalFor(
      renderBox,
      devicePixelRatio,
      rootPhysicalSize,
    );
    final clampedVis = visibility.clamp(0.0, 1.0);
    final blur = style.blurRadius * clampedVis;
    final hasExternalBlur = blur > _RenderKyantLiquidGlass._externalBlurThreshold;
    final out = Float64List(48);
    _RenderKyantLiquidGlass._populateUniforms(
      out,
      transform: transform,
      passPhysical: passPhysical,
      size: renderBox.size,
      dpr: devicePixelRatio,
      rootPhysicalSize: rootPhysicalSize,
      style: style,
      borderRadius: borderRadius,
      isCircle: isCircle,
      isCapsule: isCapsule,
      isDark: isDark,
      visibility: clampedVis,
      pressPos: pressPos,
      pressIntensity: pressIntensity.clamp(0.0, 1.0),
      hasExternalBlur: hasExternalBlur,
      inShaderBlurLogical: hasExternalBlur ? 0.0 : blur,
    );
    return out;
  }

  @override
  State<KyantLiquidGlass> createState() => _KyantLiquidGlassState();
}

class _KyantLiquidGlassState extends State<KyantLiquidGlass> {
  @override
  void initState() {
    super.initState();
    if (widget.enabled && KyantLiquidGlassEngine.isSupported && KyantLiquidGlassEngine.program == null) {
      unawaited(KyantLiquidGlassEngine.warmUp());
      KyantLiquidGlassEngine.readyListenable.addListener(_onShaderReady);
    }
  }

  @override
  void didUpdateWidget(covariant KyantLiquidGlass oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.enabled && !oldWidget.enabled && KyantLiquidGlassEngine.isSupported && KyantLiquidGlassEngine.program == null) {
      unawaited(KyantLiquidGlassEngine.warmUp());
      KyantLiquidGlassEngine.readyListenable.removeListener(_onShaderReady);
      KyantLiquidGlassEngine.readyListenable.addListener(_onShaderReady);
    }
  }

  void _onShaderReady() {
    KyantLiquidGlassEngine.readyListenable.removeListener(_onShaderReady);
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    KyantLiquidGlassEngine.readyListenable.removeListener(_onShaderReady);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Keep constant widget tree depth across visibility 0.0 -> 1.0 transitions so
    // dialogs, sheets, popovers, and toasts NEVER unmount/remount on Frame 1!
    // `_RenderKyantLiquidGlass.paint` already fast-paths `visibility <= 0.001`.
    if (!widget.enabled) {
      return widget.child;
    }

    final t = GrassBagTokens.of(context);
    final program = KyantLiquidGlassEngine.program;
    final style = widget.style.tuned(AndroidGlassTuningScope.of(context));
    final useGpuShader = program != null && KyantLiquidGlassEngine.isSupported;

    final Widget scopedChild = widget.markAsGlassAncestor
        ? KyantGlassAncestorScope(child: widget.child)
        : widget.child;

    if (!useGpuShader) {
      return _KyantFallbackGlass(
        style: style,
        borderRadius: widget.borderRadius,
        isCapsule: widget.isCapsule,
        isCircle: widget.isCircle,
        isDark: t.isDark,
        visibility: widget.visibility,
        pressPos: widget.pressPos,
        pressIntensity: widget.pressIntensity,
        clipBehavior: widget.clipBehavior,
        child: scopedChild,
      );
    }

    // Subscribe unconditionally to MediaQuery so live macOS window resizing, Retina-to-1x
    // multi-monitor DPI switches, and iOS/iPadOS rotation / Split View / Stage Manager updates
    // always refresh shader box bounds and pass size (View.maybeOf only notifies on view swap!).
    final mqSize = MediaQuery.sizeOf(context);
    final mqDpr = MediaQuery.devicePixelRatioOf(context);
    final view = View.maybeOf(context);
    final dpr = mqDpr > 0 ? mqDpr : (view?.devicePixelRatio ?? 1.0);
    final rootPhysicalSize = view?.physicalSize ?? (mqSize * dpr);

    return _KyantShaderBox(
      program: program,
      style: style,
      borderRadius: widget.borderRadius,
      isCapsule: widget.isCapsule,
      isCircle: widget.isCircle,
      isDark: t.isDark,
      devicePixelRatio: dpr,
      rootPhysicalSize: rootPhysicalSize,
      visibility: widget.visibility,
      pressPos: widget.pressPos,
      pressIntensity: widget.pressIntensity,
      clipBehavior: widget.clipBehavior,
      child: scopedChild,
    );
  }
}

class _KyantFallbackGlass extends StatelessWidget {
  const _KyantFallbackGlass({
    required this.style,
    required this.borderRadius,
    required this.isCapsule,
    required this.isCircle,
    required this.isDark,
    required this.visibility,
    required this.pressPos,
    required this.pressIntensity,
    required this.clipBehavior,
    required this.child,
  });

  final KyantLiquidGlassStyle style;
  final BorderRadius borderRadius;
  final bool isCapsule;
  final bool isCircle;
  final bool isDark;
  final double visibility;
  final Offset pressPos;
  final double pressIntensity;
  final Clip clipBehavior;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final effectiveRadius = isCircle || isCapsule
        ? BorderRadius.circular(999)
        : borderRadius;
    final hasTint = style.tintColor.a > 0.001;
    final baseBg = hasTint
        ? style.tintColor.withValues(alpha: (style.tintColor.a * visibility).clamp(0.0, 1.0))
        : (style.surfaceColor.a > 0.001
            ? style.surfaceColor.withValues(alpha: (style.surfaceColor.a * visibility).clamp(0.0, 1.0))
            : (isDark
                ? Colors.white.withValues(alpha: 0.12 * visibility)
                : Colors.white.withValues(alpha: 0.56 * visibility)));
    final ShapeBorder shape = isCircle
        ? const CircleBorder()
        : (isCapsule
            ? const StadiumBorder()
            : RoundedSuperellipseBorder(borderRadius: effectiveRadius));

    Widget content = child;
    if (clipBehavior != Clip.none) {
      content = isCircle
          ? ClipOval(clipBehavior: clipBehavior, child: content)
          : (isCapsule
              ? ClipRRect(borderRadius: effectiveRadius, clipBehavior: clipBehavior, child: content)
              : ClipRSuperellipse(
                  borderRadius: effectiveRadius,
                  clipBehavior: clipBehavior,
                  child: content,
                ));
    }

    final painted = CustomPaint(
      foregroundPainter: _KyantFallbackRimPainter(
        style: style,
        borderRadius: borderRadius,
        isCapsule: isCapsule,
        isCircle: isCircle,
        isDark: isDark,
        visibility: visibility,
        pressPos: pressPos,
        pressIntensity: pressIntensity,
      ),
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: baseBg,
          shape: shape,
          shadows: visibility <= 0.01
              ? const []
              : [
                  for (final s in style.shadows)
                    BoxShadow(
                      color: s.color.withValues(alpha: s.color.a * visibility),
                      blurRadius: s.blurRadius,
                      spreadRadius: s.spreadRadius,
                      offset: s.offset,
                    ),
                ],
        ),
        child: content,
      ),
    );

    if (style.blurRadius <= 0.01) {
      return painted;
    }

    final sigma = (style.fallbackBlurRadius * visibility).clamp(0.0, 60.0);
    final blurred = BackdropFilter(
      enabled: sigma > 0.01,
      filter: ui.ImageFilter.blur(
        sigmaX: sigma,
        sigmaY: sigma,
        tileMode: TileMode.mirror,
      ),
      child: painted,
    );
    if (isCircle) {
      return ClipOval(child: blurred);
    }
    if (isCapsule) {
      return ClipRRect(borderRadius: effectiveRadius, child: blurred);
    }
    return ClipRSuperellipse(borderRadius: effectiveRadius, child: blurred);
  }
}

class _KyantFallbackRimPainter extends CustomPainter {
  const _KyantFallbackRimPainter({
    required this.style,
    required this.borderRadius,
    required this.isCapsule,
    required this.isCircle,
    required this.isDark,
    required this.visibility,
    required this.pressPos,
    required this.pressIntensity,
  });

  final KyantLiquidGlassStyle style;
  final BorderRadius borderRadius;
  final bool isCapsule;
  final bool isCircle;
  final bool isDark;
  final double visibility;
  final Offset pressPos;
  final double pressIntensity;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || visibility <= 0.01) return;
    final rect = Offset.zero & size;
    final useCircular = isCircle || isCapsule;
    final rrect = _resolveRRect(size, borderRadius, isCapsule: isCapsule, isCircle: isCircle);
    final superellipse = useCircular ? null : _resolveRSuperellipse(size, borderRadius);

    if (pressIntensity > 0.01) {
      final radius = math.max(size.shortestSide * 0.82, 20.0);
      final intensity = (pressIntensity * visibility).clamp(0.0, 1.0);
      final glow = (isDark ? 0.05 : 0.075) * intensity;
      canvas.save();
      if (useCircular) {
        canvas.clipRRect(rrect);
      } else {
        canvas.clipRSuperellipse(superellipse!);
      }
      canvas.drawRect(
        rect,
        Paint()
          ..shader = RadialGradient(
            colors: [
              Colors.white.withValues(alpha: glow),
              const Color(0x00FFFFFF),
            ],
          ).createShader(Rect.fromCircle(center: pressPos, radius: radius)),
      );
      canvas.restore();
    }

    if (style.highlightKind != KyantHighlightKind.none && style.highlightAlpha > 0.01) {
      final sw = style.highlightWidth.clamp(0.5, 1.5);
      final alpha = (style.highlightAlpha * visibility).clamp(0.0, 1.0);
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = sw;
      if (style.highlightKind == KyantHighlightKind.plain) {
        paint.color = Colors.white.withValues(alpha: alpha * (isDark ? 0.72 : 0.90));
      } else {
        paint.shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Colors.white.withValues(alpha: alpha * (isDark ? 0.85 : 0.95)),
            Colors.white.withValues(alpha: alpha * (isDark ? 0.03 : 0.14)),
            Colors.white.withValues(alpha: alpha * (isDark ? 0.55 : 0.72)),
          ],
          stops: const [0.0, 0.50, 1.0],
        ).createShader(rect);
      }
      if (useCircular) {
        canvas.drawRRect(rrect.deflate(sw * 0.5), paint);
      } else {
        canvas.drawRSuperellipse(superellipse!.deflate(sw * 0.5), paint);
      }
    }
  }

  @override
  bool shouldRepaint(covariant _KyantFallbackRimPainter old) =>
      old.style != style ||
      old.borderRadius != borderRadius ||
      old.isCapsule != isCapsule ||
      old.isCircle != isCircle ||
      old.isDark != isDark ||
      old.visibility != visibility ||
      old.pressPos != pressPos ||
      old.pressIntensity != pressIntensity;
}

RRect _resolveRRect(
  Size size,
  BorderRadius borderRadius, {
  required bool isCapsule,
  required bool isCircle,
}) {
  final rect = Offset.zero & size;
  final maxR = size.shortestSide * 0.5;
  if (isCircle || isCapsule) {
    return RRect.fromRectAndRadius(rect, Radius.circular(maxR));
  }
  return RRect.fromRectAndCorners(
    rect,
    topLeft: Radius.circular(borderRadius.topLeft.x.clamp(0.0, maxR)),
    topRight: Radius.circular(borderRadius.topRight.x.clamp(0.0, maxR)),
    bottomRight: Radius.circular(borderRadius.bottomRight.x.clamp(0.0, maxR)),
    bottomLeft: Radius.circular(borderRadius.bottomLeft.x.clamp(0.0, maxR)),
  );
}

RSuperellipse _resolveRSuperellipse(Size size, BorderRadius borderRadius) {
  final rect = Offset.zero & size;
  final maxR = size.shortestSide * 0.5;
  return RSuperellipse.fromRectAndCorners(
    rect,
    topLeft: Radius.circular(borderRadius.topLeft.x.clamp(0.0, maxR)),
    topRight: Radius.circular(borderRadius.topRight.x.clamp(0.0, maxR)),
    bottomRight: Radius.circular(borderRadius.bottomRight.x.clamp(0.0, maxR)),
    bottomLeft: Radius.circular(borderRadius.bottomLeft.x.clamp(0.0, maxR)),
  );
}

class _KyantShaderBox extends SingleChildRenderObjectWidget {
  const _KyantShaderBox({
    required this.program,
    required this.style,
    required this.borderRadius,
    required this.isCapsule,
    required this.isCircle,
    required this.isDark,
    required this.devicePixelRatio,
    required this.rootPhysicalSize,
    required this.visibility,
    required this.pressPos,
    required this.pressIntensity,
    required this.clipBehavior,
    required super.child,
  });

  final ui.FragmentProgram program;
  final KyantLiquidGlassStyle style;
  final BorderRadius borderRadius;
  final bool isCapsule;
  final bool isCircle;
  final bool isDark;
  final double devicePixelRatio;
  final Size rootPhysicalSize;
  final double visibility;
  final Offset pressPos;
  final double pressIntensity;
  final Clip clipBehavior;

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderKyantLiquidGlass(
      program: program,
      style: style,
      borderRadius: borderRadius,
      isCapsule: isCapsule,
      isCircle: isCircle,
      isDark: isDark,
      devicePixelRatio: devicePixelRatio,
      rootPhysicalSize: rootPhysicalSize,
      visibility: visibility,
      pressPos: pressPos,
      pressIntensity: pressIntensity,
      clipBehavior: clipBehavior,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderKyantLiquidGlass renderObject,
  ) {
    renderObject
      ..style = style
      ..borderRadius = borderRadius
      ..isCapsule = isCapsule
      ..isCircle = isCircle
      ..isDark = isDark
      ..devicePixelRatio = devicePixelRatio
      ..rootPhysicalSize = rootPhysicalSize
      ..visibility = visibility
      ..pressPos = pressPos
      ..pressIntensity = pressIntensity
      ..clipBehavior = clipBehavior;
  }
}

/// Custom [BackdropFilterLayer] placed INSIDE `_backdropClipHandle.layer` (`ClipRRectLayer`).
///
/// Because [alwaysNeedsAddToScene] is `true`, Flutter's `updateSubtreeNeedsAddToScene()`
/// ALWAYS marks both this layer AND its parent `ClipRRectLayer` / `RepaintBoundary` dirty for
/// scene building — eliminating retained-layer stale `uBoxBounds` clipping & whiteout bugs
/// during scrolling, card resizing, drawer drags, and spring transforms!
/// When the widget hasn't moved since the last frame, `_syncFilterForComposite` takes the
/// O(1) fast path with zero uniform writes and zero `ImageFilter` allocations.
class _KyantBackdropFilterLayer extends BackdropFilterLayer {
  _KyantBackdropFilterLayer();

  _RenderKyantLiquidGlass? renderObject;

  @override
  bool get alwaysNeedsAddToScene => true;

  // Always submitted. The default filter setter calls markNeedsAddToScene,
  // which Flutter prohibits for alwaysNeedsAddToScene layers.
  @override
  ui.ImageFilter? filter;

  @override
  void addToScene(ui.SceneBuilder builder) {
    final ro = renderObject;
    if (ro != null && ro.attached) {
      ro._syncFilterForComposite(this);
    }
    super.addToScene(builder);
  }
}

class _RenderKyantLiquidGlass extends RenderProxyBox {
  /// Blur radii `<= 3.2dp` run directly inside `kyant_liquid_glass.frag` (single GPU pass,
  /// zero second `BackdropFilterLayer` readback!). Larger frosted/sheet bokeh blurs use
  /// Flutter's separable `ImageFilter.blur` pass first + a fast 1–3 tap lens shader.
  static const double _externalBlurThreshold = 3.2;

  _RenderKyantLiquidGlass({
    required ui.FragmentProgram program,
    required KyantLiquidGlassStyle style,
    required BorderRadius borderRadius,
    required bool isCapsule,
    required bool isCircle,
    required bool isDark,
    required double devicePixelRatio,
    required Size rootPhysicalSize,
    required double visibility,
    required Offset pressPos,
    required double pressIntensity,
    required Clip clipBehavior,
  })  : _shader = program.fragmentShader(),
        _style = style,
        _borderRadius = borderRadius,
        _isCapsule = isCapsule,
        _isCircle = isCircle,
        _isDark = isDark,
        _dpr = devicePixelRatio,
        _rootPhysicalSize = rootPhysicalSize,
        _visibility = visibility,
        _pressPos = pressPos,
        _pressIntensity = pressIntensity,
        _clipBehavior = clipBehavior;

  ui.FragmentShader? _shader;
  final LayerHandle<ClipRRectLayer> _backdropClipHandle =
      LayerHandle<ClipRRectLayer>();
  final LayerHandle<ClipRSuperellipseLayer> _backdropSuperClipHandle =
      LayerHandle<ClipRSuperellipseLayer>();
  final LayerHandle<BackdropFilterLayer> _blurLayerHandle =
      LayerHandle<BackdropFilterLayer>();
  final LayerHandle<_KyantBackdropFilterLayer> _shaderLayerHandle =
      LayerHandle<_KyantBackdropFilterLayer>();
  final LayerHandle<ClipRRectLayer> _childClipHandle =
      LayerHandle<ClipRRectLayer>();
  final LayerHandle<ClipRSuperellipseLayer> _childSuperClipHandle =
      LayerHandle<ClipRSuperellipseLayer>();

  ui.ImageFilter? _cachedBlurFilter;
  double _cachedBlurSigma = -1.0;
  ui.ImageFilter? _cachedShaderFilter;
  Matrix4? _lastWrittenTransform;
  Rect? _lastPassPhysical;
  Size? _lastWrittenSize;
  bool _uniformsDirty = true;
  final Float64List _uniformBuf = Float64List(48);

  // Type-keyed classification for dynamic ImageFilter/ColorFilter render objects
  // (0 = no subpass, 1 = subpass if isRepaintBoundary, 2 = always subpass) so
  // `node.runtimeType.toString()` runs at most once per class instead of per frame.
  static final Map<Type, int> _subpassTypeCache = <Type, int>{};

  KyantLiquidGlassStyle _style;
  set style(KyantLiquidGlassStyle value) {
    if (_style == value) return;
    _style = value;
    _uniformsDirty = true;
    markNeedsPaint();
  }

  BorderRadius _borderRadius;
  set borderRadius(BorderRadius value) {
    if (_borderRadius == value) return;
    _borderRadius = value;
    _uniformsDirty = true;
    markNeedsPaint();
  }

  bool _isCapsule;
  set isCapsule(bool value) {
    if (_isCapsule == value) return;
    _isCapsule = value;
    _uniformsDirty = true;
    markNeedsPaint();
  }

  bool _isCircle;
  set isCircle(bool value) {
    if (_isCircle == value) return;
    _isCircle = value;
    _uniformsDirty = true;
    markNeedsPaint();
  }

  bool _isDark;
  set isDark(bool value) {
    if (_isDark == value) return;
    _isDark = value;
    _uniformsDirty = true;
    markNeedsPaint();
  }

  double _dpr;
  set devicePixelRatio(double value) {
    if (_dpr == value) return;
    _dpr = value;
    _uniformsDirty = true;
    markNeedsPaint();
  }

  Size _rootPhysicalSize;
  set rootPhysicalSize(Size value) {
    if (_rootPhysicalSize == value) return;
    _rootPhysicalSize = value;
    _uniformsDirty = true;
    markNeedsPaint();
  }

  double _visibility;
  set visibility(double value) {
    final next = value.clamp(0.0, 1.0);
    if ((_visibility - next).abs() < 0.0005) return;
    _visibility = next;
    _uniformsDirty = true;
    markNeedsPaint();
  }

  Offset _pressPos;
  set pressPos(Offset value) {
    if (_pressPos == value) return;
    _pressPos = value;
    _uniformsDirty = true;
    markNeedsPaint();
  }

  double _pressIntensity;
  set pressIntensity(double value) {
    final next = value.clamp(0.0, 1.0);
    if ((_pressIntensity - next).abs() < 0.0005) return;
    _pressIntensity = next;
    _uniformsDirty = true;
    markNeedsPaint();
  }

  Clip _clipBehavior;
  set clipBehavior(Clip value) {
    if (_clipBehavior == value) return;
    _clipBehavior = value;
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => true;

  @override
  void dispose() {
    _shaderLayerHandle.layer?.renderObject = null;
    _backdropClipHandle.layer = null;
    _backdropSuperClipHandle.layer = null;
    _blurLayerHandle.layer = null;
    _shaderLayerHandle.layer = null;
    _childClipHandle.layer = null;
    _childSuperClipHandle.layer = null;
    _cachedShaderFilter = null;
    _shader?.dispose();
    _shader = null;
    super.dispose();
  }

  static bool _opensOffscreenSubpass(RenderObject node) {
    if (node is RenderBackdropFilter) return node.enabled;
    if (node is RenderShaderMask) {
      return true;
    }
    if (node is RenderOpacity) {
      final a = (node.opacity * 255).round();
      return a > 0 && a < 255;
    }
    if (node is RenderAnimatedOpacity) {
      final a = (node.opacity.value * 255).round();
      return a > 0 && a < 255;
    }
    if (node is RenderClipRect) {
      return node.clipBehavior == Clip.antiAliasWithSaveLayer;
    }
    if (node is RenderClipRRect) {
      return node.clipBehavior == Clip.antiAliasWithSaveLayer;
    }
    if (node is RenderClipRSuperellipse) {
      return node.clipBehavior == Clip.antiAliasWithSaveLayer;
    }
    if (node is RenderClipOval) {
      return node.clipBehavior == Clip.antiAliasWithSaveLayer;
    }
    if (node is RenderClipPath) {
      return node.clipBehavior == Clip.antiAliasWithSaveLayer;
    }
    if (node is RenderPhysicalModel) {
      return node.clipBehavior == Clip.antiAliasWithSaveLayer;
    }
    if (node is RenderPhysicalShape) {
      return node.clipBehavior == Clip.antiAliasWithSaveLayer;
    }
    // Any ImageFilter / ColorFilter saveLayer render box in Flutter's rendering library:
    // classify each RenderObject Type once and cache to avoid per-frame String allocations!
    final rt = node.runtimeType;
    var kind = _subpassTypeCache[rt];
    if (kind == null) {
      final name = rt.toString();
      if (name.contains('ImageFilter')) {
        kind = 1;
      } else if (name.contains('ColorFilter')) {
        kind = 2;
      } else {
        kind = 0;
      }
      _subpassTypeCache[rt] = kind;
    }
    if (kind == 1) return node.isRepaintBoundary;
    return kind == 2;
  }

  /// Always delegate to Flutter's canonical `RenderObject.getTransformTo(null)`.
  ///
  /// Do NOT hand-roll ancestor walks up to `cur == null`: `RenderView` is the
  /// root node and its `applyPaintTransform` multiplies by `_rootTransform`
  /// (`devicePixelRatio` scaling). Flutter's `getTransformTo(null)` explicitly
  /// stops at `fromPath.length - 2` (before `RenderView`) so the returned
  /// matrix is guaranteed to stay in logical view coordinates rather than
  /// physical pixels (which would cause `dpr^2` offset/size/radius corruption).
  static Matrix4 _resolveLogicalTransform(RenderObject target) =>
      target.getTransformTo(null);

  static Rect _resolvePassPhysicalFor(
    RenderObject target,
    double dpr,
    Size rootPhysicalSize,
  ) {
    // Check if an ancestor Impeller offscreen EntityPass (`BackdropFilter`, `ShaderMask`,
    // fractional `OpacityLayer`, `ImageFiltered`, or `antiAliasWithSaveLayer`) wraps this
    // subtree so `uPassSize` and `uBoxBounds` stay 0.00px locked to `FlutterFragCoord()`!
    RenderObject? node = target.parent;
    while (node != null) {
      if (node is RenderBox &&
          node.attached &&
          node.hasSize &&
          _opensOffscreenSubpass(node)) {
        final local = Offset.zero & node.size;
        final global = MatrixUtils.transformRect(node.getTransformTo(null), local);
        final rootLogical = Offset.zero & (rootPhysicalSize / dpr);
        final clipped = global.intersect(rootLogical);
        if (!clipped.isEmpty) {
          return Rect.fromLTRB(
            (clipped.left * dpr).floorToDouble(),
            (clipped.top * dpr).floorToDouble(),
            (clipped.right * dpr).ceilToDouble(),
            (clipped.bottom * dpr).ceilToDouble(),
          );
        }
      }
      node = node.parent;
    }
    return Offset.zero & rootPhysicalSize;
  }

  Rect _resolvePassPhysical() =>
      _resolvePassPhysicalFor(this, _dpr, _rootPhysicalSize);

  static void _populateUniforms(
    Float64List out, {
    required Matrix4 transform,
    required Rect passPhysical,
    required Size size,
    required double dpr,
    required Size rootPhysicalSize,
    required KyantLiquidGlassStyle style,
    required BorderRadius borderRadius,
    required bool isCircle,
    required bool isCapsule,
    required bool isDark,
    required double visibility,
    required Offset pressPos,
    required double pressIntensity,
    required bool hasExternalBlur,
    required double inShaderBlurLogical,
  }) {
    final boxGlobal = MatrixUtils.transformRect(transform, Offset.zero & size);
    final boxPhysOriginX = boxGlobal.left * dpr - passPhysical.left;
    final boxPhysOriginY = boxGlobal.top * dpr - passPhysical.top;
    final boxPhysW = math.max(1.0, boxGlobal.width * dpr);
    final boxPhysH = math.max(1.0, boxGlobal.height * dpr);

    final scaleFactor = size.shortestSide > 0
        ? (boxGlobal.shortestSide / size.shortestSide).clamp(0.1, 4.0)
        : 1.0;
    final maxPhysR = math.min(boxPhysW, boxPhysH) * 0.5;
    final double rTL;
    final double rTR;
    final double rBR;
    final double rBL;
    if (isCircle || isCapsule) {
      rTL = maxPhysR;
      rTR = maxPhysR;
      rBR = maxPhysR;
      rBL = maxPhysR;
    } else {
      final k = scaleFactor * dpr;
      rTL = (borderRadius.topLeft.x * k).clamp(0.0, maxPhysR);
      rTR = (borderRadius.topRight.x * k).clamp(0.0, maxPhysR);
      rBR = (borderRadius.bottomRight.x * k).clamp(0.0, maxPhysR);
      rBL = (borderRadius.bottomLeft.x * k).clamp(0.0, maxPhysR);
    }

    final sx = size.width > 0 ? boxGlobal.width / size.width : 1.0;
    final sy = size.height > 0 ? boxGlobal.height / size.height : 1.0;
    final effScaleDpr = scaleFactor * dpr;

    final s = style;
    final angleRad = s.highlightAngleDeg * (math.pi / 180.0);

    // 0..1: uPassSize
    out[0] = math.max(1.0, passPhysical.width);
    out[1] = math.max(1.0, passPhysical.height);
    // 2..5: uBoxBounds
    out[2] = boxPhysOriginX;
    out[3] = boxPhysOriginY;
    out[4] = boxPhysW;
    out[5] = boxPhysH;
    // 6..9: uCornerRadii
    out[6] = rTL;
    out[7] = rTR;
    out[8] = rBR;
    out[9] = rBL;
    // 10..13: uLensParams
    out[10] = s.refractionHeight * effScaleDpr * visibility;
    out[11] = s.refractionAmount * effScaleDpr * visibility;
    out[12] = s.depthEffect ? 1.0 : 0.0;
    out[13] = s.chromaticAberration * visibility;
    // 14..17: uColorControls
    out[14] = s.brightness;
    out[15] = s.contrast;
    out[16] = s.saturation;
    out[17] = visibility;
    // 18..21: uSurfaceColor (straight RGBA)
    out[18] = s.surfaceColor.r;
    out[19] = s.surfaceColor.g;
    out[20] = s.surfaceColor.b;
    out[21] = s.surfaceColor.a;
    // 22..25: uTintColor (straight RGBA)
    out[22] = s.tintColor.r;
    out[23] = s.tintColor.g;
    out[24] = s.tintColor.b;
    out[25] = s.tintColor.a;
    // 26..29: uHighlightParams
    out[26] = s.highlightKind.shaderValue;
    out[27] = s.highlightAlpha;
    out[28] = angleRad;
    out[29] = s.highlightFalloff;
    // 30..33: uEdgeParams
    out[30] = s.highlightWidth * dpr;
    out[31] = s.highlightBlur * dpr;
    out[32] = s.innerShadowRadius * effScaleDpr;
    out[33] = s.innerShadowAlpha;
    // 34..37: uInteractiveParams
    out[34] = pressPos.dx * sx * dpr;
    out[35] = pressPos.dy * sy * dpr;
    out[36] = pressIntensity;
    out[37] = hasExternalBlur ? 1.0 : 0.0;
    // 38..41: uExtraParams
    out[38] = s.ambientEdgeDarken;
    out[39] = isDark ? 1.0 : 0.0;
    // Regular uses a dimensionless control, never the fallback blur in px.
    out[40] = s.regularSamples > 0
        ? (s.diffusion ?? 0.5)
        : (hasExternalBlur ? 0.0 : inShaderBlurLogical * effScaleDpr);
    out[41] = s.specularSheen;
    // 42..43: Regular field radius and total flat-body texture reads.
    out[42] = s.regularFieldRadius(size.shortestSide * 0.5) * effScaleDpr;
    out[43] = s.regularBodyReads.toDouble();
    // Impeller may elide an ancestor saveLayer. Pass both origins so the
    // shader can use the actual backdrop size to recognize the root pass.
    out[44] = rootPhysicalSize.width;
    out[45] = rootPhysicalSize.height;
    out[46] = passPhysical.left;
    out[47] = passPhysical.top;
  }

  void _writeUniforms(
    Matrix4 transform,
    Rect passPhysical,
    bool hasExternalBlur,
    double inShaderBlurLogical,
  ) {
    final shader = _shader;
    if (shader == null || size.isEmpty) return;

    _populateUniforms(
      _uniformBuf,
      transform: transform,
      passPhysical: passPhysical,
      size: size,
      dpr: _dpr,
      rootPhysicalSize: _rootPhysicalSize,
      style: _style,
      borderRadius: _borderRadius,
      isCircle: _isCircle,
      isCapsule: _isCapsule,
      isDark: _isDark,
      visibility: _visibility,
      pressPos: _pressPos,
      pressIntensity: _pressIntensity,
      hasExternalBlur: hasExternalBlur,
      inShaderBlurLogical: inShaderBlurLogical,
    );
    for (var i = 0; i < 48; i++) {
      shader.setFloat(i, _uniformBuf[i]);
    }

    _lastWrittenTransform = transform;
    _lastPassPhysical = passPhysical;
    _lastWrittenSize = size;
    _uniformsDirty = false;
  }

  void _syncFilterForComposite(_KyantBackdropFilterLayer layer) {
    final shader = _shader;
    if (!attached || shader == null || !hasSize || size.isEmpty) return;
    Matrix4 currentTransform;
    try {
      currentTransform = _resolveLogicalTransform(this);
    } catch (_) {
      return;
    }
    final filter = _lensFilter(currentTransform, _resolvePassPhysical());
    if (layer.filter != filter) layer.filter = filter;
  }

  /// Only cache uniforms and the filter wrapper. The source backdrop must
  /// stay live while text scrolls or moves behind a stationary control.
  ui.ImageFilter _lensFilter(Matrix4 transform, Rect passPhysical) {
    final cached = _cachedShaderFilter;
    if (cached != null &&
        !_uniformsDirty &&
        _lastWrittenSize == size &&
        passPhysical == _lastPassPhysical &&
        MatrixUtils.matrixEquals(transform, _lastWrittenTransform)) {
      return cached;
    }
    final blur = _style.blurRadius * _visibility;
    final external = blur > _externalBlurThreshold;
    _writeUniforms(transform, passPhysical, external, external ? 0.0 : blur);
    return _cachedShaderFilter = ui.ImageFilter.shader(_shader!);
  }

  Path? _cachedShadowClipPath;
  Object? _cachedShadowGeomKey;
  double _cachedShadowMaxExtent = -1.0;

  void _paintOuterShadows(
    Canvas canvas,
    Offset offset, {
    required bool useCircular,
    required RRect rrect,
    required RSuperellipse? superellipse,
  }) {
    if (_style.shadows.isEmpty || _visibility <= 0.01) return;
    var maxExtent = 16.0;
    for (final s in _style.shadows) {
      final ext = s.blurRadius * 2.5 +
          s.spreadRadius.abs() +
          math.max(s.offset.dx.abs(), s.offset.dy.abs()) +
          12.0;
      if (ext > maxExtent) maxExtent = ext;
    }
    final Object geomKey = useCircular ? rrect : superellipse!;
    if (_cachedShadowClipPath == null ||
        _cachedShadowGeomKey != geomKey ||
        (_cachedShadowMaxExtent - maxExtent).abs() > 0.1) {
      _cachedShadowGeomKey = geomKey;
      _cachedShadowMaxExtent = maxExtent;
      final p = Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(rrect.outerRect.inflate(maxExtent));
      if (useCircular) {
        p.addRRect(rrect);
      } else {
        p.addRSuperellipse(superellipse!);
      }
      _cachedShadowClipPath = p;
    }

    canvas.save();
    if (offset != Offset.zero) {
      canvas.translate(offset.dx, offset.dy);
    }
    canvas.clipPath(_cachedShadowClipPath!);
    for (final s in _style.shadows) {
      final paint = Paint()
        ..color = s.color.withValues(alpha: s.color.a * _visibility)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, s.blurSigma);
      if (useCircular) {
        final shadowRRect = s.spreadRadius == 0.0
            ? rrect.shift(s.offset)
            : rrect.inflate(s.spreadRadius).shift(s.offset);
        canvas.drawRRect(shadowRRect, paint);
      } else {
        final shadowSuper = s.spreadRadius == 0.0
            ? superellipse!.shift(s.offset)
            : superellipse!.inflate(s.spreadRadius).shift(s.offset);
        canvas.drawRSuperellipse(shadowSuper, paint);
      }
    }
    canvas.restore();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!attached || size.isEmpty || _shader == null || _visibility <= 0.001) {
      super.paint(context, offset);
      return;
    }

    final useCircular = _isCircle || _isCapsule;
    final rrect = _resolveRRect(
      size,
      _borderRadius,
      isCapsule: _isCapsule,
      isCircle: _isCircle,
    );
    final superellipse = useCircular ? null : _resolveRSuperellipse(size, _borderRadius);

    // 1. Paint inverse-clipped outer elevation shadow (exact 0.00px match to glass contour!)
    _paintOuterShadows(
      context.canvas,
      offset,
      useCircular: useCircular,
      rrect: rrect,
      superellipse: superellipse,
    );

    // 2. Write exact physical-pixel uniforms for this frame (and re-sync automatically
    //    at composite time inside `_KyantBackdropFilterLayer.addToScene` if scrolled/moved!)
    final transform = _resolveLogicalTransform(this);
    final passPhysical = _resolvePassPhysical();
    final effectiveBlur = _style.blurRadius * _visibility;
    final hasExternalBlur = effectiveBlur > _externalBlurThreshold;
    final lensFilter = _lensFilter(transform, passPhysical);

    if (hasExternalBlur) {
      if (_cachedBlurFilter == null || (_cachedBlurSigma - effectiveBlur).abs() > 0.01) {
        _cachedBlurFilter = ui.ImageFilter.blur(
          sigmaX: effectiveBlur,
          sigmaY: effectiveBlur,
          tileMode: TileMode.mirror,
        );
        _cachedBlurSigma = effectiveBlur;
      }
      (_blurLayerHandle.layer ??= BackdropFilterLayer()).filter = _cachedBlurFilter!;
    } else {
      _blurLayerHandle.layer = null;
    }

    final shaderLayer = (_shaderLayerHandle.layer ??= _KyantBackdropFilterLayer())
      ..renderObject = this
      ..filter = lensFilter;

    // 3. Push shape-clipped single-pass (or external-bokeh + lens) pass with EMPTY child painters
    //    so child widgets paint cleanly in root coordinates after!
    void pushBackdropPasses(PaintingContext ctx, Offset off) {
      if (_blurLayerHandle.layer case final blurLayer?) {
        ctx.pushLayer(blurLayer, (c, o) {}, off);
      }
      ctx.pushLayer(shaderLayer, (c, o) {}, off);
    }

    if (useCircular) {
      _backdropSuperClipHandle.layer = null;
      _backdropClipHandle.layer = context.pushClipRRect(
        needsCompositing,
        offset,
        Offset.zero & size,
        rrect,
        pushBackdropPasses,
        clipBehavior: Clip.antiAlias,
        oldLayer: _backdropClipHandle.layer,
      );
    } else {
      _backdropClipHandle.layer = null;
      _backdropSuperClipHandle.layer = context.pushClipRSuperellipse(
        needsCompositing,
        offset,
        Offset.zero & size,
        superellipse!,
        pushBackdropPasses,
        clipBehavior: Clip.antiAlias,
        oldLayer: _backdropSuperClipHandle.layer,
      );
    }

    // 4. Paint child content cleanly ON TOP of the finished Liquid Glass surface!
    if (_clipBehavior != Clip.none) {
      if (useCircular) {
        _childSuperClipHandle.layer = null;
        _childClipHandle.layer = context.pushClipRRect(
          needsCompositing,
          offset,
          Offset.zero & size,
          rrect,
          super.paint,
          clipBehavior: _clipBehavior,
          oldLayer: _childClipHandle.layer,
        );
      } else {
        _childClipHandle.layer = null;
        _childSuperClipHandle.layer = context.pushClipRSuperellipse(
          needsCompositing,
          offset,
          Offset.zero & size,
          superellipse!,
          super.paint,
          clipBehavior: _clipBehavior,
          oldLayer: _childSuperClipHandle.layer,
        );
      }
    } else {
      _childClipHandle.layer = null;
      _childSuperClipHandle.layer = null;
      super.paint(context, offset);
    }
  }
}

/// Faithful port of Kyant0 `InteractiveHighlight.kt` + `LiquidButton.kt` elastic drag-stretch:
/// - Spring `pressProgress` (`stiffness: 300, dampingRatio: 0.5`)
/// - Magnetic `tanh` offset follow + directional `scaleX`/`scaleY` stretch
/// - Feeds live `pressPos` & `pressIntensity` directly into [KyantLiquidGlass] shader!
/// - Automatically defers press inside `Scrollable`s so vertical scrolling never fights touches.
class KyantInteractiveGlassButton extends StatefulWidget {
  const KyantInteractiveGlassButton({
    super.key,
    required this.child,
    required this.style,
    required this.onTap,
    this.enabled = true,
    this.isCapsule = true,
    this.isCircle = false,
    this.borderRadius = BorderRadius.zero,
    this.width,
    this.height,
    this.padding,
    this.alignment = Alignment.center,
    this.haptic = true,
    this.clipBehavior = Clip.none,
    this.visibility = 1.0,
    this.materializeAnimation,
    this.suppressStretch = false,
  });

  final Widget child;
  final KyantLiquidGlassStyle style;
  final VoidCallback? onTap;
  final bool enabled;
  final bool isCapsule;
  final bool isCircle;
  final BorderRadius borderRadius;
  final double? width;
  final double? height;
  final EdgeInsetsGeometry? padding;
  final AlignmentGeometry alignment;
  final bool haptic;
  final Clip clipBehavior;
  final double visibility;
  final Animation<double>? materializeAnimation;
  final bool suppressStretch;

  @override
  State<KyantInteractiveGlassButton> createState() =>
      _KyantInteractiveGlassButtonState();
}

class _KyantInteractiveGlassButtonState extends State<KyantInteractiveGlassButton>
    with TickerProviderStateMixin {
  final UiUiFlexAnimator _flex = UiUiFlexAnimator();
  final _TickBus _bus = _TickBus();
  late Listenable _mergedListenable;
  Ticker? _ticker;
  Duration? _lastElapsed;

  int? _activePointer;
  Offset _startPos = Offset.zero;
  Offset _lastMovePos = Offset.zero;
  int _lastMoveUs = 0;
  Offset _moveVel = Offset.zero;
  final Stopwatch _moveClock = Stopwatch()..start();
  bool _inScrollable = false;
  bool _engaged = false;
  bool _didEngage = false;
  Timer? _scrollDeferTimer;

  void _rebuildMergedListenable() {
    final matAnim = widget.materializeAnimation;
    _mergedListenable = matAnim != null
        ? Listenable.merge([_bus, matAnim])
        : _bus;
  }

  @override
  void initState() {
    super.initState();
    _rebuildMergedListenable();
  }

  Size _measuredSize() {
    final rb = mounted ? context.findRenderObject() : null;
    final measured = rb is RenderBox && rb.hasSize ? rb.size : null;
    final h = widget.height ?? measured?.height ?? 44.0;
    final w = widget.width ?? measured?.width ?? (h * 2.2);
    return Size(math.max(w, 1.0), math.max(h, 1.0));
  }

  void _ensureTicking() {
    if (!mounted) return;
    _ticker ??= createTicker(_onTick);
    if (!_ticker!.isActive) {
      _lastElapsed = null;
      _ticker!.start();
    }
  }

  void _stopTicker() {
    if (_ticker != null && _ticker!.isActive) {
      _ticker!.stop();
    }
    _lastElapsed = null;
  }

  void _onTick(Duration elapsed) {
    final double dt;
    if (_lastElapsed == null) {
      dt = 1.0 / 60.0;
    } else {
      dt = ((elapsed - _lastElapsed!).inMicroseconds / 1000000.0).clamp(0.001, 0.033);
    }
    _lastElapsed = elapsed;
    final settled = _flex.advance(dt);
    if (settled) {
      _stopTicker();
    }
    _bus.notify();
  }

  void _engage() {
    if (_engaged || !mounted) return;
    final reduce = MediaQuery.disableAnimationsOf(context);
    _engaged = true;
    _didEngage = true;
    _flex.engage(
      size: _measuredSize(),
      localTouch: _startPos,
      liftEnabled: !widget.suppressStretch,
      flexEnabled: !widget.suppressStretch && !_inScrollable,
      reduceMotion: reduce,
    );
    if (reduce) {
      _stopTicker();
      _bus.notify();
    } else {
      _ensureTicking();
    }
  }

  void _release({bool force = false}) {
    _scrollDeferTimer?.cancel();
    _scrollDeferTimer = null;
    if (_activePointer == null && !force) return;
    _activePointer = null;
    _engaged = false;
    final vel = Offset(
      _moveVel.dx.clamp(-600.0, 600.0),
      _moveVel.dy.clamp(-600.0, 600.0),
    );
    _moveVel = Offset.zero;
    final reduce = mounted && MediaQuery.disableAnimationsOf(context);
    _flex.release(
      size: _measuredSize(),
      velocity: vel,
      reduceMotion: reduce,
    );
    if (reduce) {
      _stopTicker();
      _bus.notify();
    } else if (!_flex.isAtRest || (_ticker?.isActive ?? false)) {
      _ensureTicking();
    }
  }

  void _quickPulse() {
    if (!mounted || MediaQuery.disableAnimationsOf(context)) return;
    _flex.quickPulse(
      size: _measuredSize(),
      localTouch: _startPos,
      reduceMotion: false,
    );
    _ensureTicking();
  }

  @override
  void didUpdateWidget(covariant KyantInteractiveGlassButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.materializeAnimation != widget.materializeAnimation) {
      _rebuildMergedListenable();
    }
    if ((oldWidget.enabled && !widget.enabled) ||
        (!oldWidget.suppressStretch && widget.suppressStretch)) {
      _release(force: true);
    }
  }

  @override
  void dispose() {
    _scrollDeferTimer?.cancel();
    _ticker?.dispose();
    _bus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.enabled && widget.onTap != null;

    final Widget paddedChild = widget.padding != null
        ? Padding(padding: widget.padding!, child: widget.child)
        : widget.child;
    final Widget innerContent;
    if (widget.width != null) {
      innerContent = SizedBox(
        width: widget.width,
        height: widget.height,
        child: Align(alignment: widget.alignment, child: paddedChild),
      );
    } else if (widget.height != null) {
      innerContent = ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: widget.height!,
          maxHeight: widget.height!,
        ),
        child: Center(
          widthFactor: 1.0,
          child: paddedChild,
        ),
      );
    } else {
      innerContent = paddedChild;
    }

    // Constant widget tree depth across rest, press, negative rebound, disabled,
    // and materialization so `_KyantLiquidGlassState` & GLSL shader NEVER unmount!
    final animatedGlass = RepaintBoundary(
      child: ListenableBuilder(
        listenable: _mergedListenable,
        child: innerContent,
        builder: (context, child) {
          final atRest = _flex.isAtRest;
          final matVis =
              (widget.materializeAnimation?.value ?? widget.visibility).clamp(0.0, 1.0);
          final contentAlpha = (matVis * (active ? 1.0 : 0.45)).clamp(0.0, 1.0);

          final Widget visualChild = contentAlpha >= 0.999
              ? child!
              : Opacity(opacity: contentAlpha, child: child!);

          final glass = KyantLiquidGlass(
            style: widget.style,
            isCapsule: widget.isCapsule,
            isCircle: widget.isCircle,
            borderRadius: widget.borderRadius,
            visibility: matVis * (active ? 1.0 : 0.72),
            pressPos: _flex.glowPosition,
            pressIntensity: _flex.glowOpacity,
            clipBehavior: widget.clipBehavior,
            child: visualChild,
          );

          final Matrix4 mat;
          if (atRest || widget.suppressStretch) {
            mat = Matrix4.identity();
          } else {
            final sx = _flex.scaleX.clamp(0.92, 1.12);
            final sy = _flex.scaleY.clamp(0.92, 1.12);
            mat = Matrix4.identity()
              ..translateByDouble(_flex.translationX, _flex.translationY, 0.0, 1.0)
              ..scaleByDouble(sx, sy, 1.0, 1.0);
          }

          return Transform(
            alignment: Alignment.center,
            transform: mat,
            child: glass,
          );
        },
      ),
    );

    return IgnorePointer(
      ignoring: !active,
      child: MouseRegion(
        cursor: active ? SystemMouseCursors.click : SystemMouseCursors.basic,
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: active
              ? (e) {
                  if (_activePointer != null) return;
                  _scrollDeferTimer?.cancel();
                  _activePointer = e.pointer;
                  _startPos = e.localPosition;
                  _lastMovePos = e.localPosition;
                  _lastMoveUs = _moveClock.elapsedMicroseconds;
                  _moveVel = Offset.zero;
                  _engaged = false;
                  _didEngage = false;
                  _inScrollable = Scrollable.maybeOf(context) != null;
                  if (_inScrollable) {
                    _scrollDeferTimer = Timer(const Duration(milliseconds: 50), _engage);
                  } else {
                    _engage();
                  }
                }
              : null,
          onPointerMove: active
              ? (e) {
                  if (_activePointer != e.pointer) return;
                  final delta = e.localPosition - _startPos;
                  if (_inScrollable && delta.distance > 11.0) {
                    _release();
                    return;
                  }
                  if (!_engaged) return;
                  final nowUs = _moveClock.elapsedMicroseconds;
                  final dtSec = ((nowUs - _lastMoveUs) / 1000000.0).clamp(0.004, 0.08);
                  final instVel = (e.localPosition - _lastMovePos) / dtSec;
                  _moveVel = Offset(
                    _moveVel.dx * 0.65 + instVel.dx * 0.35,
                    _moveVel.dy * 0.65 + instVel.dy * 0.35,
                  );
                  _lastMovePos = e.localPosition;
                  _lastMoveUs = nowUs;
                  final size = _measuredSize();
                  final clipped = Offset(
                    e.localPosition.dx.clamp(0.0, size.width),
                    e.localPosition.dy.clamp(0.0, size.height),
                  );
                  final reduce = MediaQuery.disableAnimationsOf(context);
                  _flex.track(
                    size: size,
                    localTouch: clipped,
                    translation: Offset(
                      delta.dx.clamp(-80.0, 80.0),
                      delta.dy.clamp(-80.0, 80.0),
                    ),
                    internalTranslation: clipped - _startPos,
                    liftEnabled: !widget.suppressStretch,
                    flexEnabled: !widget.suppressStretch && !_inScrollable,
                    reduceMotion: reduce,
                  );
                  if (!reduce) {
                    _ensureTicking();
                  }
                }
              : null,
          onPointerUp: active
              ? (e) {
                  if (_activePointer == e.pointer) _release();
                }
              : null,
          onPointerCancel: active
              ? (e) {
                  if (_activePointer == e.pointer) _release();
                }
              : null,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: active
                ? () {
                    if (!_didEngage) _quickPulse();
                    if (widget.haptic) HapticFeedback.lightImpact();
                    widget.onTap?.call();
                  }
                : null,
            child: animatedGlass,
          ),
        ),
      ),
    );
  }
}

class _TickBus extends ChangeNotifier {
  void notify() => notifyListeners();
}

class _KyantSpringChannel {
  _KyantSpringChannel({
    required double initialValue,
    required double stiffness,
    required double dampingRatio,
  }) : _channel = UiUiSpringChannel(
          initialValue: initialValue,
          spring: UiUiSpring.fromPhysical(
            mass: 1.0,
            stiffness: stiffness,
            damping: 2.0 * dampingRatio * math.sqrt(stiffness),
            allowOverdamping: dampingRatio > 1.0,
          ),
        );

  final UiUiSpringChannel _channel;

  double get position => _channel.position;
  set position(double v) => _channel.position = v;

  double get velocity => _channel.velocity;
  set velocity(double v) => _channel.velocity = v;

  double get target => _channel.target;
  set target(double v) => _channel.target = v;

  bool step(double dt, {required double posEps, required double velEps}) =>
      _channel.advance(dt, posEps: posEps, velEps: velEps);

  void snap(double v) => _channel.snap(v);

  bool isSettled({required double posEps, required double velEps}) =>
      _channel.isSettled(posEps: posEps, velEps: velEps);
}

/// Faithful port of Kyant0 `DampedDragAnimation.kt` physics controller used by
/// `LiquidSlider`, `LiquidToggle`, and `LiquidSegmentedControl`:
/// - `valueSpring`: dampingRatio 1.0, stiffness 1000
/// - `pressSpring`: dampingRatio 1.0, stiffness 1000
/// - `scaleXSpring`: dampingRatio 0.6, stiffness 250 (bouncy horizontal swell!)
/// - `scaleYSpring`: dampingRatio 0.7, stiffness 250 (bouncy vertical swell!)
/// - `velocitySpring`: dampingRatio 0.5, stiffness 300 (fluid squash & stretch!)
///
/// Driven by ONE persistent [Ticker] (never restarting `Ticker._startTime` on continuous
/// 60/120Hz pointer moves, eliminating Flutter's `animateWith` drag starvation completely!).
class KyantDampedDragController extends ChangeNotifier {
  KyantDampedDragController({
    required TickerProvider vsync,
    required double initialValue,
    required this.minValue,
    required this.maxValue,
    this.initialScale = 1.0,
    this.pressedScale = 1.5,
  })  : _val = _KyantSpringChannel(
          initialValue: initialValue,
          stiffness: 1000.0,
          dampingRatio: 1.0,
        ),
        _press = _KyantSpringChannel(
          initialValue: 0.0,
          stiffness: 1000.0,
          dampingRatio: 1.0,
        ),
        _scaleX = _KyantSpringChannel(
          initialValue: initialScale,
          stiffness: 250.0,
          dampingRatio: 0.6,
        ),
        _scaleY = _KyantSpringChannel(
          initialValue: initialScale,
          stiffness: 250.0,
          dampingRatio: 0.7,
        ),
        _vel = _KyantSpringChannel(
          initialValue: 0.0,
          stiffness: 300.0,
          dampingRatio: 0.5,
        ) {
    _ticker = vsync.createTicker(_onTick);
  }

  double minValue;
  double maxValue;
  final double initialScale;
  final double pressedScale;

  final _KyantSpringChannel _val;
  final _KyantSpringChannel _press;
  final _KyantSpringChannel _scaleX;
  final _KyantSpringChannel _scaleY;
  final _KyantSpringChannel _vel;

  late final Ticker _ticker;
  final Stopwatch _clock = Stopwatch()..start();
  Duration? _lastElapsed;
  int _lastSampleUs = 0;
  double _lastSampleVal = 0.0;
  double _smoothedVel = 0.0;
  bool _pendingRelease = false;
  Timer? _velDecayTimer;
  Timer? _releaseTimer;
  bool _disposed = false;

  double get _span => math.max(maxValue - minValue, 1e-4);
  double get value => _val.position;
  double get targetValue => _val.target;
  double get progress {
    final span = maxValue - minValue;
    if (span <= 0.0) return 0.0;
    return ((_val.position - minValue) / span).clamp(0.0, 1.0);
  }

  double get pressProgress => _press.position.clamp(0.0, 1.0);
  double get scaleX => _scaleX.position.clamp(0.75, 2.0);
  double get scaleY => _scaleY.position.clamp(0.75, 2.0);
  double get velocity => _vel.position;

  void _ensureTicking() {
    if (_disposed || _ticker.isActive) return;
    _lastElapsed = null;
    _ticker.start();
  }

  void _onTick(Duration elapsed) {
    if (_disposed) {
      _ticker.stop();
      return;
    }
    final double dt;
    if (_lastElapsed == null) {
      dt = 1.0 / 60.0;
    } else {
      final raw = (elapsed - _lastElapsed!).inMicroseconds / 1000000.0;
      dt = raw.clamp(0.001, 0.033);
    }
    _lastElapsed = elapsed;

    final valEps = (_span * 0.001).clamp(1e-4, 0.01);
    final valSettled = _val.step(dt, posEps: valEps, velEps: valEps * 8.0);

    // Faithful Kyant0 DampedDragAnimation.kt:96-105: keep the crystal lens expanded
    // while gliding to target, then release once within 2.5% of span.
    if (_pendingRelease && (_val.position - _val.target).abs() <= _span * 0.025) {
      _pendingRelease = false;
      _press.target = 0.0;
      _scaleX.target = initialScale;
      _scaleY.target = initialScale;
      _vel.target = 0.0;
    }

    final pressSettled = _press.step(dt, posEps: 0.001, velEps: 0.01);
    final sxSettled = _scaleX.step(dt, posEps: 0.001, velEps: 0.01);
    final sySettled = _scaleY.step(dt, posEps: 0.001, velEps: 0.01);
    final velSettled = _vel.step(dt, posEps: 0.02, velEps: 0.1);

    if (valSettled && pressSettled && sxSettled && sySettled && velSettled && !_pendingRelease) {
      _ticker.stop();
      _lastElapsed = null;
    }
    notifyListeners();
  }

  // Accessibility changes can arrive mid-fling. Cancel both wakeups and
  // settle every channel now so a stale release cannot restart the ticker.
  void _snapReduced(double value, {bool pressed = false}) {
    _releaseTimer?.cancel();
    _velDecayTimer?.cancel();
    if (_ticker.isActive) _ticker.stop();
    _lastElapsed = null;
    _pendingRelease = false;
    _smoothedVel = 0.0;
    _val.snap(value);
    _vel.snap(0.0);
    _press.snap(pressed ? 1.0 : 0.0);
    _scaleX.snap(initialScale);
    _scaleY.snap(initialScale);
    notifyListeners();
  }

  void press({bool reduceMotion = false}) {
    if (_disposed) return;
    _releaseTimer?.cancel();
    _pendingRelease = false;
    _lastSampleUs = _clock.elapsedMicroseconds;
    _lastSampleVal = _val.position;
    _smoothedVel = 0.0;
    if (reduceMotion) {
      _snapReduced(_val.target, pressed: true);
      return;
    }
    _press.target = 1.0;
    _scaleX.target = pressedScale;
    _scaleY.target = pressedScale;
    _ensureTicking();
  }

  void release({bool reduceMotion = false, int delayMs = 0}) {
    if (_disposed) return;
    _releaseTimer?.cancel();
    void doRelease() {
      if (_disposed) return;
      if (reduceMotion) {
        _snapReduced(_val.target);
        return;
      }
      if ((_val.position - _val.target).abs() > _span * 0.025) {
        _pendingRelease = true;
      } else {
        _pendingRelease = false;
        _press.target = 0.0;
        _scaleX.target = initialScale;
        _scaleY.target = initialScale;
        _vel.target = 0.0;
      }
      _ensureTicking();
    }

    if (delayMs > 0 && !reduceMotion) {
      _releaseTimer = Timer(Duration(milliseconds: delayMs), doRelease);
    } else {
      doRelease();
    }
  }

  void updateRange(double minV, double maxV, double currentV, {bool reduceMotion = false}) {
    minValue = minV;
    maxValue = maxV;
    final clamped = currentV.clamp(minValue, maxValue);
    if (reduceMotion) {
      _snapReduced(clamped);
      return;
    }
    _val.target = clamped;
    _ensureTicking();
  }

  void updateValue(double nextValue, {bool reduceMotion = false, bool trackVelocity = true}) {
    if (_disposed) return;
    final clamped = nextValue.clamp(minValue, maxValue);
    if (reduceMotion) {
      _snapReduced(clamped, pressed: _press.target > 0.5);
      return;
    }

    if (trackVelocity) {
      final nowUs = _clock.elapsedMicroseconds;
      final dtSec = ((nowUs - _lastSampleUs) / 1000000.0).clamp(0.005, 0.12);
      final instantVel = ((clamped - _lastSampleVal) / _span) / dtSec;
      _lastSampleUs = nowUs;
      _lastSampleVal = clamped;
      _smoothedVel = (_smoothedVel * 0.62 + instantVel * 0.38).clamp(-16.0, 16.0);
      _vel.target = _smoothedVel;
      _velDecayTimer?.cancel();
      _velDecayTimer = Timer(const Duration(milliseconds: 55), () {
        if (!_disposed) {
          _smoothedVel = 0.0;
          _vel.target = 0.0;
          _ensureTicking();
        }
      });
    }

    _val.target = clamped;
    _ensureTicking();
  }

  /// Hands off finger fling velocity seamlessly into the spring settlement without
  /// re-calling [press] or injecting a stop-start delay.
  void settleTo(
    double nextValue, {
    double normalizedVelocity = 0.0,
    bool reduceMotion = false,
  }) {
    if (_disposed) return;
    final clamped = nextValue.clamp(minValue, maxValue);
    _velDecayTimer?.cancel();
    _smoothedVel = 0.0;
    if (reduceMotion) {
      _snapReduced(clamped);
      return;
    }
    final clampedNormVel = normalizedVelocity.clamp(-16.0, 16.0);
    _val.target = clamped;
    if (clampedNormVel.abs() > 0.05) {
      _val.velocity = clampedNormVel * _span;
      _vel.target = clampedNormVel;
    } else {
      _vel.target = 0.0;
    }
    release(reduceMotion: false);
    _ensureTicking();
  }

  void snapValue(double nextValue) {
    if (_disposed) return;
    final clamped = nextValue.clamp(minValue, maxValue);
    _val.snap(clamped);
    notifyListeners();
  }

  void animateToValue(double nextValue, {bool reduceMotion = false}) {
    if (_disposed) return;
    final clamped = nextValue.clamp(minValue, maxValue);
    if (reduceMotion) {
      _snapReduced(clamped);
      return;
    }
    press();
    _val.target = clamped;
    _vel.target = 0.0;
    _ensureTicking();
    release(delayMs: 90);
  }

  @override
  void dispose() {
    _disposed = true;
    _velDecayTimer?.cancel();
    _releaseTimer?.cancel();
    _ticker.dispose();
    super.dispose();
  }
}

/// Interactive Kyant0 `InteractiveHighlight.kt` floating glass container host:
/// - Drives materialization visibility (`materializeAnimation`) without unmounting children
/// - When [interactiveGlow] is true, feeds live touch-point coordinates (`pressPos`) & spring
///   `pressIntensity` straight into [KyantLiquidGlass]'s single-pass shader spotlight!
class KyantInteractiveGlassSurface extends StatefulWidget {
  const KyantInteractiveGlassSurface({
    super.key,
    required this.child,
    required this.style,
    this.borderRadius = BorderRadius.zero,
    this.isCapsule = false,
    this.isCircle = false,
    this.interactiveGlow = false,
    this.width,
    this.height,
    this.padding,
    this.alignment,
    this.visibility = 1.0,
    this.materializeAnimation,
    this.foregroundBuilder,
    this.clipBehavior = Clip.none,
    this.markAsGlassAncestor = true,
  });

  final Widget child;
  final KyantLiquidGlassStyle style;
  final BorderRadius borderRadius;
  final bool isCapsule;
  final bool isCircle;
  final bool interactiveGlow;
  final double? width;
  final double? height;
  final EdgeInsetsGeometry? padding;
  final AlignmentGeometry? alignment;
  final double visibility;
  final Animation<double>? materializeAnimation;

  /// Composite the cached foreground using the material's clamped progress
  /// in the same frame, without another animation listener or backdrop pass.
  final Widget Function(double visibility, Widget child)? foregroundBuilder;
  final Clip clipBehavior;
  final bool markAsGlassAncestor;

  @override
  State<KyantInteractiveGlassSurface> createState() =>
      _KyantInteractiveGlassSurfaceState();
}

class _KyantInteractiveGlassSurfaceState extends State<KyantInteractiveGlassSurface>
    with SingleTickerProviderStateMixin {
  final UiUiSpringChannel _glow = UiUiSpringChannel(
    initialValue: 0.0,
    spring: UiUiGlassSprings.glowRise,
  );
  final UiUiSpringChannel _glowX = UiUiSpringChannel(
    initialValue: 0.0,
    spring: UiUiGlassSprings.glowTrack,
  );
  final UiUiSpringChannel _glowY = UiUiSpringChannel(
    initialValue: 0.0,
    spring: UiUiGlassSprings.glowTrack,
  );
  final _TickBus _bus = _TickBus();
  late Listenable _merged;
  Ticker? _ticker;
  Duration? _lastElapsed;
  int? _activePointer;

  void _rebuildMerged() {
    final mat = widget.materializeAnimation;
    _merged = mat != null ? Listenable.merge([_bus, mat]) : _bus;
  }

  @override
  void initState() {
    super.initState();
    _rebuildMerged();
  }

  @override
  void didUpdateWidget(covariant KyantInteractiveGlassSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.materializeAnimation != widget.materializeAnimation) {
      _rebuildMerged();
    }
    if (oldWidget.interactiveGlow && !widget.interactiveGlow) {
      _activePointer = null;
      _glow.snap(0.0);
      _stopTicker();
    }
  }

  void _ensureTicking() {
    if (!mounted) return;
    _ticker ??= createTicker(_onTick);
    if (!_ticker!.isActive) {
      _lastElapsed = null;
      _ticker!.start();
    }
  }

  void _stopTicker() {
    if (_ticker != null && _ticker!.isActive) {
      _ticker!.stop();
    }
    _lastElapsed = null;
  }

  void _onTick(Duration elapsed) {
    final dt = _lastElapsed == null
        ? (1.0 / 60.0)
        : ((elapsed - _lastElapsed!).inMicroseconds / 1000000.0).clamp(0.001, 0.033);
    _lastElapsed = elapsed;
    final g = _glow.advance(dt, posEps: 0.001, velEps: 0.005);
    final gx = _glowX.advance(dt, posEps: 0.05, velEps: 0.2);
    final gy = _glowY.advance(dt, posEps: 0.05, velEps: 0.2);
    if (g && gx && gy) {
      _stopTicker();
    }
    _bus.notify();
  }

  void _animateGlow(double target) {
    if (!mounted || MediaQuery.disableAnimationsOf(context)) {
      _glow.snap(0.0);
      _stopTicker();
      _bus.notify();
      return;
    }
    _glow.retarget(
      target,
      spring: target > 0.5 ? UiUiGlassSprings.glowRise : UiUiGlassSprings.glowFade,
    );
    _ensureTicking();
  }

  @override
  void dispose() {
    _ticker?.dispose();
    _bus.dispose();
    super.dispose();
  }

  Widget _wrapLayout(Widget inner) {
    if (widget.width == null &&
        widget.height == null &&
        widget.padding == null &&
        widget.alignment == null) {
      return inner;
    }
    return Container(
      width: widget.width,
      height: widget.height,
      padding: widget.padding,
      alignment: widget.alignment,
      child: inner,
    );
  }

  @override
  Widget build(BuildContext context) {
    final content = _wrapLayout(widget.child);

    if (!widget.interactiveGlow && widget.materializeAnimation == null) {
      return KyantLiquidGlass(
        style: widget.style,
        borderRadius: widget.borderRadius,
        isCapsule: widget.isCapsule,
        isCircle: widget.isCircle,
        visibility: widget.visibility,
        clipBehavior: widget.clipBehavior,
        markAsGlassAncestor: widget.markAsGlassAncestor,
        child: content,
      );
    }

    final glass = ListenableBuilder(
      listenable: _merged,
      child: content,
      builder: (_, child) {
        final vis = (widget.materializeAnimation?.value ?? widget.visibility).clamp(0.0, 1.0);
        final press = _glow.position.clamp(0.0, 1.0);
        return KyantLiquidGlass(
          style: widget.style,
          borderRadius: widget.borderRadius,
          isCapsule: widget.isCapsule,
          isCircle: widget.isCircle,
          visibility: vis,
          pressPos: Offset(_glowX.position, _glowY.position),
          pressIntensity: widget.interactiveGlow ? press : 0.0,
          clipBehavior: widget.clipBehavior,
          markAsGlassAncestor: widget.markAsGlassAncestor,
          child: widget.foregroundBuilder?.call(vis, child!) ?? child!,
        );
      },
    );

    if (!widget.interactiveGlow) return glass;

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        if (_activePointer != null) return;
        _activePointer = e.pointer;
        _glowX.snap(e.localPosition.dx);
        _glowY.snap(e.localPosition.dy);
        _animateGlow(1.0);
      },
      onPointerMove: (e) {
        if (_activePointer != e.pointer) return;
        if (mounted && MediaQuery.disableAnimationsOf(context)) return;
        _glowX.retarget(e.localPosition.dx, spring: UiUiGlassSprings.glowTrack);
        _glowY.retarget(e.localPosition.dy, spring: UiUiGlassSprings.glowTrack);
        _ensureTicking();
      },
      onPointerUp: (e) {
        if (_activePointer != e.pointer) return;
        _activePointer = null;
        _animateGlow(0.0);
      },
      onPointerCancel: (e) {
        if (_activePointer != e.pointer) return;
        _activePointer = null;
        _animateGlow(0.0);
      },
      child: glass,
    );
  }
}

/// Faithful Flutter Impeller port of `ktiays/UiUi` `SwitchModernVisualElement` +
/// `LiquidLensView` (`63×28` capsule track, `37×24` resting pill thumb -> `58×38.3` lifted
/// crystal-clear refracting liquid glass lens on touch/drag/tap):
/// - Zero GPU shaders at rest (`lift <= 0.005`)
/// - Immediate press-down lift, 220ms minimum `lensHangTime` on quick taps, exact UiUi
///   `knobPosition` (`0.30/1.0`) & `wellSpring` (`0.68/0.40`) springs, and `±12pt` (`0.55`)
///   over-drag rubberband resistance!
/// - Adapts cleanly across `liquid`, `frosted`, and `solid` tiers + `disableAnimations`.
class KyantLiquidSwitch extends StatefulWidget {
  const KyantLiquidSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    this.activeColor,
    this.inactiveColor,
    this.tier = GrassBagGlassTier.liquid,
    this.opticalStrength = 0.50,
    this.reduceDispersion = false,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final Color? activeColor;
  final Color? inactiveColor;
  final GrassBagGlassTier tier;
  final double opticalStrength;
  final bool reduceDispersion;

  @override
  State<KyantLiquidSwitch> createState() => _KyantLiquidSwitchState();
}

class _KyantLiquidSwitchState extends State<KyantLiquidSwitch>
    with TickerProviderStateMixin {
  // Exact UiUi SwitchModernVisualElement.cpp constants
  static const double _trackWidth = 63.0;
  static const double _trackHeight = 28.0;
  static const double _restingThumbW = 37.0;
  static const double _restingThumbH = 24.0;
  static const double _liftedThumbW = 58.0;
  static const double _liftedThumbH = 115.0 / 3.0;
  static const double _minCenterX = 20.5;
  static const double _maxCenterX = 42.5;
  static const double _centerY = 14.0;
  static const double _panToggleThreshold = 25.0;

  late final UiUiLiquidLensController _lens;
  late final UiUiSpringChannel _knobX;
  late final UiUiSpringChannel _well;
  late final Ticker _ticker;
  final _TickBus _bus = _TickBus();
  late final Listenable _merged;

  Duration? _lastElapsed;
  bool _dragging = false;
  bool _startedOn = false;
  bool _pendingOn = false;
  double _dragStartCenterX = _minCenterX;
  double _dragAccumDx = 0.0;
  double _panSegmentDx = 0.0;
  int? _activePointer;
  Offset _pointerDownPos = Offset.zero;
  Timer? _scrollLiftTimer;
  bool _didInitDirection = false;
  bool _lastRtl = false;

  double _restCenterFor(bool on, bool isRtl) {
    final onPos = isRtl ? _minCenterX : _maxCenterX;
    final offPos = isRtl ? _maxCenterX : _minCenterX;
    return on ? onPos : offPos;
  }

  @override
  void initState() {
    super.initState();
    _lens = UiUiLiquidLensController(
      vsync: this,
      style: UiUiLiquidLensStyle.small,
      hangTimeSeconds: 0.22,
    );
    _knobX = UiUiSpringChannel(
      initialValue: widget.value ? _maxCenterX : _minCenterX,
      spring: UiUiGlassSprings.switchKnob,
    );
    _well = UiUiSpringChannel(
      initialValue: widget.value ? 1.0 : 0.0,
      spring: UiUiGlassSprings.switchWell(widget.value),
    );
    _ticker = createTicker(_onTick);
    _merged = Listenable.merge([_lens, _bus]);
    _pendingOn = widget.value;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    if (!_didInitDirection || _lastRtl != isRtl) {
      _didInitDirection = true;
      _lastRtl = isRtl;
      _knobX.snap(_restCenterFor(widget.value, isRtl));
      _well.snap(widget.value ? 1.0 : 0.0);
    }
  }

  @override
  void didUpdateWidget(covariant KyantLiquidSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value && !_dragging) {
      final isRtl = mounted && Directionality.of(context) == TextDirection.rtl;
      final reduce = mounted && MediaQuery.disableAnimationsOf(context);
      _pendingOn = widget.value;
      _animateToState(widget.value, isRtl: isRtl, reduceMotion: reduce, pulseLens: true);
    }
  }

  void _ensureTicking() {
    if (!mounted || _ticker.isActive) return;
    _lastElapsed = null;
    _ticker.start();
  }

  void _stopTicker() {
    if (_ticker.isActive) {
      _ticker.stop();
    }
    _lastElapsed = null;
  }

  void _onTick(Duration elapsed) {
    final dt = _lastElapsed == null
        ? (1.0 / 60.0)
        : ((elapsed - _lastElapsed!).inMicroseconds / 1000000.0).clamp(0.001, 0.033);
    _lastElapsed = elapsed;
    final knobDone = _knobX.advance(dt, posEps: 0.01, velEps: 0.05);
    final wellDone = _well.advance(dt, posEps: 0.001, velEps: 0.005);
    if (knobDone && wellDone && !_dragging) {
      _stopTicker();
    }
    _bus.notify();
  }

  void _animateToState(
    bool next, {
    required bool isRtl,
    required bool reduceMotion,
    bool pulseLens = false,
  }) {
    final targetX = _restCenterFor(next, isRtl);
    final targetWell = next ? 1.0 : 0.0;
    if (reduceMotion) {
      _stopTicker();
      _knobX.snap(targetX);
      _well.snap(targetWell);
      _lens.forceUnlift();
      _bus.notify();
      return;
    }
    if (pulseLens) {
      _lens.pulseTap(reduceMotion: false);
    }
    _knobX.retarget(targetX, spring: UiUiGlassSprings.switchKnob);
    _well.retarget(targetWell, spring: UiUiGlassSprings.switchWell(next));
    _ensureTicking();
  }

  void _applySwitchDragDelta(
    double deltaDx, {
    required bool isRtl,
    required bool reduce,
  }) {
    _dragAccumDx += deltaDx;
    _panSegmentDx += isRtl ? -deltaDx : deltaDx;

    final rawCenter = _dragStartCenterX + _dragAccumDx;
    final rubberCenter = UiUiGlassSprings.rubberbandPoints(
      rawCenter,
      _minCenterX,
      _maxCenterX,
      limit: 12.0,
      coefficient: 0.55,
    );

    // UiUi SwitchMVEGestureTrackingSession: 25pt directional drag or midpoint crossing
    final midX = (_minCenterX + _maxCenterX) * 0.5;
    final sideOn = isRtl ? (rawCenter < midX) : (rawCenter >= midX);
    var nextPending = _pendingOn;
    if (!_pendingOn && _panSegmentDx > _panToggleThreshold) {
      nextPending = true;
      _panSegmentDx = 0.0;
    } else if (_pendingOn && _panSegmentDx < -_panToggleThreshold) {
      nextPending = false;
      _panSegmentDx = 0.0;
    } else if (sideOn != _pendingOn) {
      nextPending = sideOn;
      _panSegmentDx = 0.0;
    }

    if (nextPending != _pendingOn) {
      _pendingOn = nextPending;
      HapticFeedback.selectionClick();
      if (reduce) {
        _well.snap(_pendingOn ? 1.0 : 0.0);
      } else {
        _well.retarget(
          _pendingOn ? 1.0 : 0.0,
          spring: UiUiGlassSprings.switchWell(_pendingOn),
        );
      }
    }

    if (reduce) {
      _knobX.snap(rubberCenter.clamp(_minCenterX, _maxCenterX));
      _bus.notify();
    } else {
      _knobX.retarget(rubberCenter, spring: UiUiGlassSprings.switchKnob);
      _ensureTicking();
    }
  }

  void _commitValue(bool next, {required bool isRtl, double velocityPxPerSec = 0.0}) {
    final cb = widget.onChanged;
    if (cb == null) return;
    final reduce = mounted && MediaQuery.disableAnimationsOf(context);
    final targetX = _restCenterFor(next, isRtl);
    final targetWell = next ? 1.0 : 0.0;
    if (reduce) {
      _stopTicker();
      _knobX.snap(targetX);
      _well.snap(targetWell);
      _lens.forceUnlift();
      _bus.notify();
    } else {
      if (velocityPxPerSec.abs() > 10.0) {
        _knobX.velocity = velocityPxPerSec.clamp(-420.0, 420.0);
      }
      _knobX.retarget(targetX, spring: UiUiGlassSprings.switchKnob);
      _well.retarget(targetWell, spring: UiUiGlassSprings.switchWell(next));
      _lens.setLifted(false, animated: true, reduceMotion: false);
      _ensureTicking();
    }
    if (next != widget.value) {
      HapticFeedback.selectionClick();
      cb(next);
    }
  }

  @override
  void dispose() {
    _scrollLiftTimer?.cancel();
    _ticker.dispose();
    _lens.dispose();
    _bus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final enabled = widget.onChanged != null;
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final activeColor = widget.activeColor ??
        (t.isDark ? const Color(0xFF30D158) : const Color(0xFF34C759));
    final inactiveColor = widget.inactiveColor ??
        (t.isDark ? const Color(0x5C787880) : const Color(0x33787878));

    final body = ListenableBuilder(
      listenable: _merged,
      builder: (context, _) {
        final wellT = _well.position.clamp(0.0, 1.0);
        final lift = _lens.liftProgress;
        final exp = _lens.expansionProgress;

        // Solid tier uses subtle horizontal pill elongation (zero lens overflow/transparency);
        // Liquid & Frosted tiers expand smoothly from 37×24 -> 58×38.33 like UiUi LiquidLensView!
        final isSolid = widget.tier == GrassBagGlassTier.solid;
        final double thumbW;
        final double thumbH;
        if (isSolid) {
          thumbW = _restingThumbW + 6.0 * exp.clamp(0.0, 1.0);
          thumbH = _restingThumbH;
        } else {
          thumbW = (_restingThumbW + (_liftedThumbW - _restingThumbW) * exp).clamp(24.0, 68.0);
          thumbH = (_restingThumbH + (_liftedThumbH - _restingThumbH) * exp).clamp(20.0, 44.0);
        }

        final centerX = _knobX.position;
        final left = centerX - thumbW * 0.5;
        final top = _centerY - thumbH * 0.5;

        final trackFill = Color.lerp(inactiveColor, activeColor, wellT)!;
        final resolvedTrackFill = enabled
            ? trackFill
            : trackFill.withValues(alpha: trackFill.a * 0.45);
        final resolvedThumbColor =
            enabled ? Colors.white : Colors.white.withValues(alpha: 0.55);

        final Widget thumbVisual;
        if (lift <= 0.005 || !enabled || isSolid) {
          thumbVisual = DecoratedBox(
            decoration: ShapeDecoration(
              color: resolvedThumbColor,
              shape: const StadiumBorder(),
              shadows: [
                BoxShadow(
                  color: Colors.black.withValues(
                    alpha: (t.isDark ? 0.28 : 0.14) * (enabled ? 1.0 : 0.45),
                  ),
                  blurRadius: 5.0,
                  offset: const Offset(0, 1.0),
                ),
              ],
            ),
            child: SizedBox(width: thumbW, height: thumbH),
          );
        } else if (widget.tier == GrassBagGlassTier.frosted) {
          final restingAlpha = (1.0 - lift * 0.62).clamp(0.38, 1.0);
          thumbVisual = DecoratedBox(
            decoration: ShapeDecoration(
              color: Colors.white.withValues(alpha: restingAlpha),
              shape: StadiumBorder(
                side: BorderSide(
                  color: Colors.white.withValues(alpha: 0.85 * lift),
                  width: 1.0,
                ),
              ),
              shadows: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: (t.isDark ? 0.30 : 0.14) + 0.08 * lift),
                  blurRadius: 5.0 + 7.0 * lift,
                  offset: Offset(0, 1.0 + 2.5 * lift),
                ),
              ],
            ),
            child: SizedBox(width: thumbW, height: thumbH),
          );
        } else {
          // Real live KyantLiquidGlass crystal magnifying droplet melting white -> crystal clear!
          final lensStyle = KyantLiquidGlassStyle.liftedLens(
            t,
            pressProgress: lift,
            baseRefractionHeight: 9.0,
            baseRefractionAmount: 19.0,
            opticalStrength: widget.opticalStrength,
            reduceDispersion: widget.reduceDispersion,
            meltWhiteSurface: true,
            highlightKind: KyantHighlightKind.ambient,
          );
          thumbVisual = KyantLiquidGlass(
            style: lensStyle,
            isCapsule: true,
            markAsGlassAncestor: false,
            child: SizedBox(width: thumbW, height: thumbH),
          );
        }

        return SizedBox(
          width: _trackWidth,
          height: _trackHeight,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned.fill(
                child: DecoratedBox(
                  decoration: ShapeDecoration(
                    color: resolvedTrackFill,
                    shape: const StadiumBorder(),
                  ),
                ),
              ),
              Positioned(
                left: left,
                top: top,
                child: thumbVisual,
              ),
            ],
          ),
        );
      },
    );

    final hitBox = ConstrainedBox(
      constraints: const BoxConstraints(minWidth: _trackWidth, minHeight: 38.0),
      child: Center(
        widthFactor: 1.0,
        heightFactor: 1.0,
        child: body,
      ),
    );

    return Semantics(
      toggled: widget.value,
      enabled: enabled,
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerDown: enabled
            ? (e) {
                if (_activePointer != null) return;
                _activePointer = e.pointer;
                _pointerDownPos = e.localPosition;
                _scrollLiftTimer?.cancel();
                final reduce = MediaQuery.disableAnimationsOf(context);
                if (reduce) return;
                if (Scrollable.maybeOf(context) != null) {
                  _scrollLiftTimer = Timer(const Duration(milliseconds: 45), () {
                    if (mounted && _activePointer == e.pointer && !_dragging) {
                      _lens.setLifted(true, animated: true, reduceMotion: false);
                    }
                  });
                } else {
                  _lens.setLifted(true, animated: true, reduceMotion: false);
                }
              }
            : null,
        onPointerMove: enabled
            ? (e) {
                if (_activePointer != e.pointer || _dragging) return;
                final delta = e.localPosition - _pointerDownPos;
                if (delta.dy.abs() > 8.0 && delta.dy.abs() > delta.dx.abs()) {
                  _scrollLiftTimer?.cancel();
                  _lens.setLifted(false, animated: true, reduceMotion: MediaQuery.disableAnimationsOf(context));
                }
              }
            : null,
        onPointerUp: enabled
            ? (e) {
                if (_activePointer != e.pointer) return;
                _activePointer = null;
                _scrollLiftTimer?.cancel();
                if (!_dragging) {
                  _lens.setLifted(
                    false,
                    animated: true,
                    reduceMotion: MediaQuery.disableAnimationsOf(context),
                  );
                }
              }
            : null,
        onPointerCancel: enabled
            ? (e) {
                if (_activePointer != e.pointer) return;
                _activePointer = null;
                _scrollLiftTimer?.cancel();
                if (!_dragging) {
                  _lens.setLifted(
                    false,
                    animated: true,
                    reduceMotion: MediaQuery.disableAnimationsOf(context),
                  );
                }
              }
            : null,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled
              ? () {
                  final next = !widget.value;
                  final reduce = mounted && MediaQuery.disableAnimationsOf(context);
                  _pendingOn = next;
                  HapticFeedback.selectionClick();
                  _animateToState(next, isRtl: isRtl, reduceMotion: reduce, pulseLens: true);
                  widget.onChanged!(next);
                }
              : null,
          onHorizontalDragStart: enabled
              ? (details) {
                  _scrollLiftTimer?.cancel();
                  _dragging = true;
                  _startedOn = widget.value;
                  _pendingOn = widget.value;
                  _dragStartCenterX = _restCenterFor(_startedOn, isRtl);
                  _dragAccumDx = 0.0;
                  _panSegmentDx = 0.0;
                  final reduce = MediaQuery.disableAnimationsOf(context);
                  _lens.setLifted(
                    true,
                    animated: true,
                    reduceMotion: reduce,
                  );
                  // Preserve initial touch-slop travel so short 63pt switch drags respond immediately.
                  final initDx = details.localPosition.dx - _pointerDownPos.dx;
                  if (initDx.abs() > 0.5) {
                    _applySwitchDragDelta(initDx, isRtl: isRtl, reduce: reduce);
                  }
                }
              : null,
          onHorizontalDragUpdate: enabled
              ? (details) {
                  _applySwitchDragDelta(
                    details.delta.dx,
                    isRtl: isRtl,
                    reduce: MediaQuery.disableAnimationsOf(context),
                  );
                }
              : null,
          onHorizontalDragEnd: enabled
              ? (details) {
                  _dragging = false;
                  final rawVx = details.primaryVelocity ?? 0.0;
                  final vx = isRtl ? -rawVx : rawVx;
                  final bool next;
                  if (vx > 240.0) {
                    next = true;
                  } else if (vx < -240.0) {
                    next = false;
                  } else {
                    next = _pendingOn;
                  }
                  _commitValue(next, isRtl: isRtl, velocityPxPerSec: rawVx * 0.25);
                }
              : null,
          onHorizontalDragCancel: enabled
              ? () {
                  _dragging = false;
                  _pendingOn = widget.value;
                  _commitValue(widget.value, isRtl: isRtl);
                }
              : null,
          child: hitBox,
        ),
      ),
    );
  }
}

/// Faithful Flutter Impeller port of `ktiays/UiUi` `SliderGlassVisualElement` +
/// `LiquidLensView`:
/// - `6dp` capsule track + `37×24` white pill thumb (`0` GPU shaders at rest!)
/// - On touch/drag, thumb lifts immediately into a `1.55×` (`57.35×37.2`) crystal-clear
///   magnifying [KyantLiquidGlass] droplet with velocity horizontal stretch & 220ms hang time!
/// - Dragging past 0% or 100% elastically stretches (`+0.73×`) & squishes the track with
///   UiUi's `12pt / 0.55` rubberband curve and magnetic drift (`0.77×`) + boundary haptics!
class KyantLiquidSlider extends StatefulWidget {
  const KyantLiquidSlider({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    this.onChangeEnd,
    this.divisions,
    this.activeColor,
    this.inactiveColor,
    this.tier = GrassBagGlassTier.liquid,
    this.opticalStrength = 0.50,
    this.reduceDispersion = false,
  });

  final double value;
  final double min;
  final double max;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeEnd;
  final int? divisions;
  final Color? activeColor;
  final Color? inactiveColor;
  final GrassBagGlassTier tier;
  final double opticalStrength;
  final bool reduceDispersion;

  @override
  State<KyantLiquidSlider> createState() => _KyantLiquidSliderState();
}

class _KyantLiquidSliderState extends State<KyantLiquidSlider>
    with TickerProviderStateMixin {
  // Exact UiUi SliderGlassVisualElement.cpp constants
  static const double _height = 44.0;
  static const double _trackHeight = 6.0;
  static const double _restingThumbW = 37.0;
  static const double _restingThumbH = 24.0;
  static const double _liftedScale = 1.55;
  static const double _stretchLimitPt = 12.0;
  static const double _rubberbandCoeff = 0.55;
  static const double _stretchWidthFactor = 0.73;
  static const double _driftTranslationFactor = 0.77;
  static const double _releaseProjectionSec = 0.099;
  static const double _releaseProjectionThresholdPt = 10.0;

  late final UiUiLiquidLensController _lens;
  late final UiUiSpringChannel _normVal;
  late final UiUiSpringChannel _velStretch;
  late final Ticker _ticker;
  final _TickBus _bus = _TickBus();
  late final Listenable _merged;

  Duration? _lastElapsed;
  bool _dragging = false;
  double _panTargetU = 0.0;
  int? _lastDivisionTick;
  int _edgeRegion = 2; // 1 = min, 2 = middle, 3 = max
  int? _activePointer;
  Offset _pointerDownPos = Offset.zero;
  Timer? _scrollLiftTimer;
  Timer? _velDecayTimer;

  double get _safeMax => widget.max > widget.min ? widget.max : widget.min + 1.0;

  double _toNorm(double val) =>
      ((val - widget.min) / (_safeMax - widget.min)).clamp(0.0, 1.0);

  double _fromNorm(double u) =>
      (widget.min + u.clamp(0.0, 1.0) * (_safeMax - widget.min)).clamp(widget.min, _safeMax);

  double _quantize(double raw) {
    final clamped = raw.clamp(widget.min, _safeMax);
    final divs = widget.divisions;
    if (divs == null || divs <= 0) return clamped;
    final step = (_safeMax - widget.min) / divs;
    final idx = ((clamped - widget.min) / step).round().clamp(0, divs);
    return (widget.min + idx * step).clamp(widget.min, _safeMax);
  }

  void _emitFeedbackIfNeeded(double clampedNorm, double val, {required bool interactive}) {
    final divs = widget.divisions;
    if (divs != null && divs > 0) {
      final tick = ((val - widget.min) / (_safeMax - widget.min) * divs).round();
      if (_lastDivisionTick != null && _lastDivisionTick != tick) {
        HapticFeedback.selectionClick();
      }
      _lastDivisionTick = tick;
    }
    final nextRegion = clampedNorm <= 0.002 ? 1 : (clampedNorm >= 0.998 ? 3 : 2);
    if (nextRegion != _edgeRegion) {
      final prev = _edgeRegion;
      _edgeRegion = nextRegion;
      if (interactive && prev != 0 && (nextRegion == 1 || nextRegion == 3)) {
        HapticFeedback.selectionClick();
      }
    }
  }

  @override
  void initState() {
    super.initState();
    final initNorm = _toNorm(widget.value);
    _panTargetU = initNorm;
    _edgeRegion = initNorm <= 0.002 ? 1 : (initNorm >= 0.998 ? 3 : 2);
    _lens = UiUiLiquidLensController(
      vsync: this,
      style: UiUiLiquidLensStyle.small,
      hangTimeSeconds: 0.22,
    );
    _normVal = UiUiSpringChannel(
      initialValue: initNorm,
      spring: UiUiGlassSprings.sliderProgrammatic,
    );
    _velStretch = UiUiSpringChannel(
      initialValue: 0.0,
      spring: UiUiSpring.fromResponse(0.22, 0.72),
    );
    _ticker = createTicker(_onTick);
    _merged = Listenable.merge([_lens, _bus]);
  }

  @override
  void didUpdateWidget(covariant KyantLiquidSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextNorm = _toNorm(widget.value);
    if (!_dragging && (nextNorm - _normVal.target).abs() > 1e-4) {
      final reduce = mounted && MediaQuery.disableAnimationsOf(context);
      _panTargetU = nextNorm;
      if (reduce) {
        _stopTicker();
        _normVal.snap(nextNorm);
        _velStretch.snap(0.0);
        _bus.notify();
      } else {
        _normVal.retarget(nextNorm, spring: UiUiGlassSprings.sliderProgrammatic);
        _ensureTicking();
      }
    }
  }

  void _ensureTicking() {
    if (!mounted || _ticker.isActive) return;
    _lastElapsed = null;
    _ticker.start();
  }

  void _stopTicker() {
    if (_ticker.isActive) {
      _ticker.stop();
    }
    _lastElapsed = null;
  }

  void _onTick(Duration elapsed) {
    final dt = _lastElapsed == null
        ? (1.0 / 60.0)
        : ((elapsed - _lastElapsed!).inMicroseconds / 1000000.0).clamp(0.001, 0.033);
    _lastElapsed = elapsed;
    final valDone = _normVal.advance(dt, posEps: 0.0005, velEps: 0.003);
    final stretchDone = _velStretch.advance(dt, posEps: 0.001, velEps: 0.005);
    if (valDone && stretchDone && !_dragging) {
      _stopTicker();
    }
    _bus.notify();
  }

  @override
  void dispose() {
    _scrollLiftTimer?.cancel();
    _velDecayTimer?.cancel();
    _ticker.dispose();
    _lens.dispose();
    _bus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final enabled = widget.onChanged != null;
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final activeColor = widget.activeColor ?? t.primary;
    final inactiveColor = widget.inactiveColor ??
        (t.isDark ? const Color(0x38FFFFFF) : const Color(0x220F172A));

    return SizedBox(
      height: _height,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final totalW = constraints.maxWidth.isFinite ? constraints.maxWidth : 200.0;
          final usableW = math.max(1.0, totalW - _restingThumbW);

          double rawNormFromDx(double dx) {
            final raw = (dx - _restingThumbW * 0.5) / usableW;
            return isRtl ? (1.0 - raw) : raw;
          }

          final visual = ListenableBuilder(
            listenable: _merged,
            builder: (context, _) {
              final lift = _lens.liftProgress;
              final exp = _lens.expansionProgress;
              final isSolid = widget.tier == GrassBagGlassTier.solid;

              // Exact UiUi SliderGlassVisualElement over-drag track stretch & squish
              final u = UiUiGlassSprings.rubberband(
                _normVal.position,
                usableW,
                stretchLimit: _stretchLimitPt,
                coefficient: _rubberbandCoeff,
              );
              final overflow = u < 0.0 ? u : math.max(u - 1.0, 0.0);
              final pixelOverflow = usableW * overflow;
              final absOverflow = pixelOverflow.abs();
              final stretchedW = math.max(1.0, totalW + _stretchWidthFactor * absOverflow);
              final tSquish = (absOverflow / _stretchLimitPt).clamp(0.0, 1.0);
              final squishedTrackH = _trackHeight * (1.0 - tSquish * 0.24);
              final trackDriftX = (isRtl ? -_driftTranslationFactor : _driftTranslationFactor) * pixelOverflow;
              final trackLeft = (totalW - stretchedW) * 0.5 + trackDriftX;

              final clampedU = u.clamp(0.0, 1.0);
              final visualU = isRtl ? (1.0 - clampedU) : clampedU;
              final activeW = (stretchedW * clampedU).clamp(0.0, stretchedW);

              // Thumb geometry + velocity horizontal stretch
              final velBoost = _velStretch.position.abs().clamp(0.0, 0.16);
              final double baseThumbW;
              final double baseThumbH;
              if (isSolid) {
                baseThumbW = _restingThumbW + 4.0 * exp.clamp(0.0, 1.0);
                baseThumbH = _restingThumbH;
              } else {
                final liftedW = _restingThumbW * _liftedScale;
                final liftedH = _restingThumbH * _liftedScale;
                baseThumbW = (_restingThumbW + (liftedW - _restingThumbW) * exp).clamp(24.0, 68.0);
                baseThumbH = (_restingThumbH + (liftedH - _restingThumbH) * exp).clamp(18.0, 44.0);
              }
              final thumbW = baseThumbW * (1.0 + velBoost);
              final thumbH = baseThumbH * (1.0 - velBoost * 0.35);

              final usableStretched = math.max(0.0, stretchedW - _restingThumbW);
              final thumbCenterX = trackLeft + _restingThumbW * 0.5 + usableStretched * visualU;
              final thumbLeft = thumbCenterX - thumbW * 0.5;
              final thumbTop = (_height - thumbH) * 0.5;

              final Widget thumbWidget;
              if (lift <= 0.005 || !enabled || isSolid) {
                thumbWidget = DecoratedBox(
                  decoration: ShapeDecoration(
                    color: enabled ? Colors.white : Colors.white.withValues(alpha: 0.55),
                    shape: const StadiumBorder(),
                    shadows: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: t.isDark ? 0.30 : 0.14),
                        blurRadius: 5.0,
                        offset: const Offset(0, 1.0),
                      ),
                    ],
                  ),
                  child: SizedBox(width: thumbW, height: thumbH),
                );
              } else if (widget.tier == GrassBagGlassTier.frosted) {
                thumbWidget = DecoratedBox(
                  decoration: ShapeDecoration(
                    color: Colors.white.withValues(alpha: (1.0 - lift * 0.62).clamp(0.38, 1.0)),
                    shape: StadiumBorder(
                      side: BorderSide(
                        color: Colors.white.withValues(alpha: 0.85 * lift),
                        width: 1.0,
                      ),
                    ),
                    shadows: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: (t.isDark ? 0.30 : 0.14) + 0.08 * lift),
                        blurRadius: 5.0 + 7.0 * lift,
                        offset: Offset(0, 1.0 + 2.5 * lift),
                      ),
                    ],
                  ),
                  child: SizedBox(width: thumbW, height: thumbH),
                );
              } else {
                final lensStyle = KyantLiquidGlassStyle.liftedLens(
                  t,
                  pressProgress: lift,
                  baseRefractionHeight: 9.5,
                  baseRefractionAmount: 18.0,
                  opticalStrength: widget.opticalStrength,
                  reduceDispersion: widget.reduceDispersion,
                  meltWhiteSurface: true,
                  highlightKind: KyantHighlightKind.ambient,
                );
                thumbWidget = KyantLiquidGlass(
                  style: lensStyle,
                  isCapsule: true,
                  markAsGlassAncestor: false,
                  child: SizedBox(width: thumbW, height: thumbH),
                );
              }

              return Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.centerLeft,
                children: [
                  Positioned(
                    left: trackLeft,
                    width: stretchedW,
                    top: (_height - squishedTrackH) * 0.5,
                    height: squishedTrackH,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(squishedTrackH * 0.5),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          ColoredBox(
                            color: enabled
                                ? inactiveColor
                                : inactiveColor.withValues(alpha: inactiveColor.a * 0.55),
                          ),
                          Align(
                            alignment: isRtl ? Alignment.centerRight : Alignment.centerLeft,
                            child: SizedBox(
                              width: activeW,
                              height: squishedTrackH,
                              child: DecoratedBox(
                                decoration: ShapeDecoration(
                                  color: enabled
                                      ? activeColor
                                      : activeColor.withValues(alpha: activeColor.a * 0.45),
                                  shape: const StadiumBorder(),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  Positioned(
                    left: thumbLeft,
                    top: thumbTop,
                    child: thumbWidget,
                  ),
                ],
              );
            },
          );

          final value = widget.value.clamp(widget.min, _safeMax);
          final divisions = widget.divisions ?? 0;
          final step = (_safeMax - widget.min) / (divisions > 0 ? divisions : 20);
          final up = _quantize(value + step);
          final down = _quantize(value - step);
          String percent(double v) =>
              '${((v - widget.min) / (_safeMax - widget.min) * 100).round()}%';

          void commitProgrammatic(double next) {
            final reduce = MediaQuery.disableAnimationsOf(context);
            final nextU = _toNorm(next);
            _panTargetU = nextU;
            if (reduce) {
              _stopTicker();
              _normVal.snap(nextU);
              _velStretch.snap(0.0);
              _lens.forceUnlift();
              _bus.notify();
            } else {
              _lens.pulseTap(reduceMotion: false);
              _normVal.retarget(nextU, spring: UiUiGlassSprings.sliderProgrammatic);
              _ensureTicking();
            }
            widget.onChanged?.call(next);
            widget.onChangeEnd?.call(next);
          }

          return Semantics(
            slider: true,
            enabled: enabled,
            value: percent(value),
            increasedValue: enabled && up > value ? percent(up) : null,
            decreasedValue: enabled && down < value ? percent(down) : null,
            onIncrease: enabled && up > value ? () => commitProgrammatic(up) : null,
            onDecrease: enabled && down < value ? () => commitProgrammatic(down) : null,
            child: Listener(
              behavior: HitTestBehavior.translucent,
              onPointerDown: enabled
                  ? (e) {
                      if (_activePointer != null) return;
                      _activePointer = e.pointer;
                      _pointerDownPos = e.localPosition;
                      _scrollLiftTimer?.cancel();
                      final reduce = MediaQuery.disableAnimationsOf(context);
                      if (reduce) return;
                      if (Scrollable.maybeOf(context) != null) {
                        _scrollLiftTimer = Timer(const Duration(milliseconds: 45), () {
                          if (mounted && _activePointer == e.pointer && !_dragging) {
                            _lens.setLifted(true, animated: true, reduceMotion: false);
                          }
                        });
                      } else {
                        _lens.setLifted(true, animated: true, reduceMotion: false);
                      }
                    }
                  : null,
              onPointerMove: enabled
                  ? (e) {
                      if (_activePointer != e.pointer || _dragging) return;
                      final delta = e.localPosition - _pointerDownPos;
                      if (delta.dy.abs() > 8.0 && delta.dy.abs() > delta.dx.abs()) {
                        _scrollLiftTimer?.cancel();
                        _lens.setLifted(
                          false,
                          animated: true,
                          reduceMotion: MediaQuery.disableAnimationsOf(context),
                        );
                      }
                    }
                  : null,
              onPointerUp: enabled
                  ? (e) {
                      if (_activePointer != e.pointer) return;
                      _activePointer = null;
                      _scrollLiftTimer?.cancel();
                      if (!_dragging) {
                        _lens.setLifted(
                          false,
                          animated: true,
                          reduceMotion: MediaQuery.disableAnimationsOf(context),
                        );
                      }
                    }
                  : null,
              onPointerCancel: enabled
                  ? (e) {
                      if (_activePointer != e.pointer) return;
                      _activePointer = null;
                      _scrollLiftTimer?.cancel();
                      if (!_dragging) {
                        _lens.setLifted(
                          false,
                          animated: true,
                          reduceMotion: MediaQuery.disableAnimationsOf(context),
                        );
                      }
                    }
                  : null,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: enabled
                    ? (details) {
                        HapticFeedback.selectionClick();
                        final next = _quantize(_fromNorm(rawNormFromDx(details.localPosition.dx)));
                        commitProgrammatic(next);
                      }
                    : null,
                onHorizontalDragStart: enabled
                    ? (details) {
                        _scrollLiftTimer?.cancel();
                        _dragging = true;
                        _lastDivisionTick = null;
                        final reduce = MediaQuery.disableAnimationsOf(context);
                        _lens.setLifted(true, animated: true, reduceMotion: reduce);
                        final rawU = rawNormFromDx(details.localPosition.dx);
                        _panTargetU = rawU;
                        final quantized = _quantize(_fromNorm(rawU));
                        final clampedU = _toNorm(quantized);
                        _emitFeedbackIfNeeded(clampedU, quantized, interactive: true);
                        if (reduce) {
                          _normVal.snap(clampedU);
                          _bus.notify();
                        } else {
                          _normVal.retarget(
                            widget.divisions != null ? clampedU : rawU,
                            spring: UiUiGlassSprings.sliderPan,
                          );
                          _ensureTicking();
                        }
                        widget.onChanged?.call(quantized);
                      }
                    : null,
                onHorizontalDragUpdate: enabled
                    ? (details) {
                        final reduce = MediaQuery.disableAnimationsOf(context);
                        final signedDx = isRtl ? -details.delta.dx : details.delta.dx;
                        _panTargetU += signedDx / usableW;
                        final quantized = _quantize(_fromNorm(_panTargetU));
                        final clampedU = _toNorm(quantized);
                        _emitFeedbackIfNeeded(clampedU, quantized, interactive: true);
                        if (reduce) {
                          _normVal.snap(clampedU);
                          _bus.notify();
                        } else {
                          _normVal.retarget(
                            widget.divisions != null ? clampedU : _panTargetU,
                            spring: UiUiGlassSprings.sliderPan,
                          );
                          final stretchTarget = (signedDx.abs() / 22.0).clamp(0.0, 0.14);
                          _velStretch.retarget(stretchTarget);
                          _velDecayTimer?.cancel();
                          _velDecayTimer = Timer(const Duration(milliseconds: 55), () {
                            if (mounted) {
                              _velStretch.retarget(0.0);
                              _ensureTicking();
                            }
                          });
                          _ensureTicking();
                        }
                        widget.onChanged?.call(quantized);
                      }
                    : null,
                onHorizontalDragEnd: enabled
                    ? (details) {
                        _dragging = false;
                        _lastDivisionTick = null;
                        _velDecayTimer?.cancel();
                        final reduce = MediaQuery.disableAnimationsOf(context);
                        final rawVx = details.primaryVelocity ?? 0.0;
                        final vNorm = usableW > 0.0 ? ((isRtl ? -rawVx : rawVx) / usableW) : 0.0;
                        final projected = _normVal.position + _releaseProjectionSec * vNorm;
                        final useProjection = usableW > 0.0 &&
                            (projected - _normVal.position).abs() >=
                                (_releaseProjectionThresholdPt / usableW);
                        final releaseU = (useProjection ? projected : _panTargetU).clamp(0.0, 1.0);
                        final finalVal = _quantize(_fromNorm(releaseU));
                        final finalU = _toNorm(finalVal);
                        _panTargetU = finalU;
                        _emitFeedbackIfNeeded(finalU, finalVal, interactive: true);
                        if (reduce) {
                          _stopTicker();
                          _normVal.snap(finalU);
                          _velStretch.snap(0.0);
                          _lens.forceUnlift();
                          _bus.notify();
                        } else {
                          _normVal.retarget(finalU, spring: UiUiGlassSprings.sliderPan);
                          _velStretch.retarget(0.0);
                          _lens.setLifted(false, animated: true, reduceMotion: false);
                          _ensureTicking();
                        }
                        if ((finalVal - widget.value).abs() > 1e-4) {
                          widget.onChanged?.call(finalVal);
                        }
                        widget.onChangeEnd?.call(finalVal);
                      }
                    : null,
                onHorizontalDragCancel: enabled
                    ? () {
                        _dragging = false;
                        _lastDivisionTick = null;
                        _velDecayTimer?.cancel();
                        final reduce = MediaQuery.disableAnimationsOf(context);
                        final finalVal = _quantize(_fromNorm(_panTargetU));
                        final finalU = _toNorm(finalVal);
                        _panTargetU = finalU;
                        if (reduce) {
                          _stopTicker();
                          _normVal.snap(finalU);
                          _velStretch.snap(0.0);
                          _lens.forceUnlift();
                          _bus.notify();
                        } else {
                          _normVal.retarget(finalU, spring: UiUiGlassSprings.sliderPan);
                          _velStretch.retarget(0.0);
                          _lens.setLifted(false, animated: true, reduceMotion: false);
                          _ensureTicking();
                        }
                        widget.onChangeEnd?.call(finalVal);
                      }
                    : null,
                child: visual,
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Faithful Flutter Impeller port of `ktiays/UiUi` `SegmentedControl` + `LiquidLensView`:
/// - Calm resting indicator pill BEHIND segment labels (`0` GPU shaders at rest!)
/// - On touch-down on selected segment, drag, or tap-to-switch, the indicator smoothly
///   expands (`+20pt` wide, `+14pt` tall) ON TOP OF the labels as a crystal-clear magnifying
///   [KyantLiquidGlass] lens with chromatic edge dispersion — physically refracting the text
///   directly beneath your finger!
/// - Exact UiUi springs (`segmentedCenter 0.40/0.85`, `segmentedDragged 0.20/0.85`), 220ms
///   minimum `lensHangTime`, and `12pt / 0.55` edge rubberband resistance!
class KyantLiquidSegmentedControl extends StatefulWidget {
  const KyantLiquidSegmentedControl({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
    required this.selectedStyle,
    required this.unselectedStyle,
    required this.bgColor,
    required this.indicatorColor,
    this.height = 40.0,
    this.tier = GrassBagGlassTier.liquid,
    this.opticalStrength = 0.50,
    this.reduceDispersion = false,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final TextStyle selectedStyle;
  final TextStyle unselectedStyle;
  final Color bgColor;
  final Color indicatorColor;
  final double height;
  final GrassBagGlassTier tier;
  final double opticalStrength;
  final bool reduceDispersion;

  @override
  State<KyantLiquidSegmentedControl> createState() =>
      _KyantLiquidSegmentedControlState();
}

class _KyantLiquidSegmentedControlState extends State<KyantLiquidSegmentedControl>
    with TickerProviderStateMixin {
  static const double _pad = 2.0;

  late final UiUiLiquidLensController _lens;
  late final UiUiSpringChannel _posIdx;
  late final Ticker _ticker;
  final _TickBus _bus = _TickBus();
  late final Listenable _merged;

  Duration? _lastElapsed;
  bool _dragging = false;
  double _dragStartIdx = 0.0;
  double _dragAccumDx = 0.0;
  int? _lastHapticIdx;
  int? _activePointer;
  Offset _pointerDownPos = Offset.zero;
  Timer? _scrollLiftTimer;

  int get _maxIdx => math.max(0, widget.labels.length - 1);

  @override
  void initState() {
    super.initState();
    final safeIdx = widget.selectedIndex.clamp(0, _maxIdx);
    _lens = UiUiLiquidLensController(
      vsync: this,
      style: UiUiLiquidLensStyle.large,
      hangTimeSeconds: 0.22,
    );
    _posIdx = UiUiSpringChannel(
      initialValue: safeIdx.toDouble(),
      spring: UiUiGlassSprings.segmentedCenter,
    );
    _ticker = createTicker(_onTick);
    _merged = Listenable.merge([_lens, _bus]);
  }

  @override
  void didUpdateWidget(covariant KyantLiquidSegmentedControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    final safeIdx = widget.selectedIndex.clamp(0, _maxIdx);
    final reduce = mounted && MediaQuery.disableAnimationsOf(context);
    if (oldWidget.labels.length != widget.labels.length) {
      _stopTicker();
      _posIdx.snap(safeIdx.toDouble());
      _lens.forceUnlift();
      _bus.notify();
    } else if (!_dragging && oldWidget.selectedIndex != widget.selectedIndex) {
      _animateToIndex(safeIdx, reduceMotion: reduce, pulseLens: true);
    }
  }

  void _ensureTicking() {
    if (!mounted || _ticker.isActive) return;
    _lastElapsed = null;
    _ticker.start();
  }

  void _stopTicker() {
    if (_ticker.isActive) {
      _ticker.stop();
    }
    _lastElapsed = null;
  }

  void _onTick(Duration elapsed) {
    final dt = _lastElapsed == null
        ? (1.0 / 60.0)
        : ((elapsed - _lastElapsed!).inMicroseconds / 1000000.0).clamp(0.001, 0.033);
    _lastElapsed = elapsed;
    final done = _posIdx.advance(dt, posEps: 0.001, velEps: 0.005);
    if (done && !_dragging) {
      _stopTicker();
    }
    _bus.notify();
  }

  void _animateToIndex(int idx, {required bool reduceMotion, bool pulseLens = false}) {
    final clamped = idx.clamp(0, _maxIdx).toDouble();
    if (reduceMotion) {
      _stopTicker();
      _posIdx.snap(clamped);
      _lens.forceUnlift();
      _bus.notify();
      return;
    }
    if (pulseLens) {
      _lens.pulseTap(reduceMotion: false);
    }
    _posIdx.retarget(clamped, spring: UiUiGlassSprings.segmentedCenter);
    _ensureTicking();
  }

  @override
  void dispose() {
    _scrollLiftTimer?.cancel();
    _ticker.dispose();
    _lens.dispose();
    _bus.dispose();
    super.dispose();
  }

  bool _isNearSelectedThumb(double localDx, double innerW, bool isRtl) {
    final count = widget.labels.length;
    if (count <= 1 || innerW <= 0) return true;
    final segW = innerW / count;
    final cur = _posIdx.position.clamp(0.0, _maxIdx.toDouble());
    final visualCur = isRtl ? (_maxIdx - cur) : cur;
    final left = _pad + visualCur * segW - 10.0;
    final right = _pad + (visualCur + 1.0) * segW + 10.0;
    return localDx >= left && localDx <= right;
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final count = widget.labels.length;
    if (count == 0) return const SizedBox.shrink();
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final safeIdx = widget.selectedIndex.clamp(0, count - 1);

    return SizedBox(
      height: widget.height,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final totalW = constraints.maxWidth.isFinite ? constraints.maxWidth : 240.0;
          final innerW = math.max(1.0, totalW - _pad * 2.0);
          final segW = innerW / count;
          final pillH = math.max(12.0, widget.height - _pad * 2.0);

          double rubberbandIdx(double rawIdx) {
            if (count <= 1 || segW <= 0.0) return 0.0;
            final rawPx = rawIdx * segW;
            final maxPx = _maxIdx * segW;
            final rbPx = UiUiGlassSprings.rubberbandPoints(
              rawPx,
              0.0,
              maxPx,
              limit: 12.0,
              coefficient: 0.55,
            );
            return rbPx / segW;
          }

          return Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (e) {
              if (_activePointer != null) return;
              if (!_isNearSelectedThumb(e.localPosition.dx, innerW, isRtl)) {
                return;
              }
              _activePointer = e.pointer;
              _pointerDownPos = e.localPosition;
              _scrollLiftTimer?.cancel();
              final reduce = MediaQuery.disableAnimationsOf(context);
              if (reduce) return;
              if (Scrollable.maybeOf(context) != null) {
                _scrollLiftTimer = Timer(const Duration(milliseconds: 45), () {
                  if (mounted && _activePointer == e.pointer && !_dragging) {
                    _lens.setLifted(true, animated: true, reduceMotion: false);
                  }
                });
              } else {
                _lens.setLifted(true, animated: true, reduceMotion: false);
              }
            },
            onPointerMove: (e) {
              if (_activePointer != e.pointer || _dragging) return;
              final delta = e.localPosition - _pointerDownPos;
              if (delta.dy.abs() > 8.0 && delta.dy.abs() > delta.dx.abs()) {
                _scrollLiftTimer?.cancel();
                _lens.setLifted(
                  false,
                  animated: true,
                  reduceMotion: MediaQuery.disableAnimationsOf(context),
                );
              }
            },
            onPointerUp: (e) {
              if (_activePointer != e.pointer) return;
              _activePointer = null;
              _scrollLiftTimer?.cancel();
              if (!_dragging) {
                _lens.setLifted(
                  false,
                  animated: true,
                  reduceMotion: MediaQuery.disableAnimationsOf(context),
                );
              }
            },
            onPointerCancel: (e) {
              if (_activePointer != e.pointer) return;
              _activePointer = null;
              _scrollLiftTimer?.cancel();
              if (!_dragging) {
                _lens.setLifted(
                  false,
                  animated: true,
                  reduceMotion: MediaQuery.disableAnimationsOf(context),
                );
              }
            },
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onHorizontalDragStart: (details) {
                if (!_isNearSelectedThumb(_pointerDownPos.dx, innerW, isRtl) &&
                    !_isNearSelectedThumb(details.localPosition.dx, innerW, isRtl)) {
                  return;
                }
                _scrollLiftTimer?.cancel();
                _dragging = true;
                _dragStartIdx = safeIdx.toDouble();
                _dragAccumDx = 0.0;
                _lastHapticIdx = safeIdx;
                final reduce = MediaQuery.disableAnimationsOf(context);
                _lens.setLifted(
                  true,
                  animated: true,
                  reduceMotion: reduce,
                );
                // Preserve initial touch-slop travel for immediate finger-locked glass lens tracking.
                final initDx = details.localPosition.dx - _pointerDownPos.dx;
                if (initDx.abs() > 0.5) {
                  _dragAccumDx += isRtl ? -initDx : initDx;
                  final rawIdx = _dragStartIdx + (_dragAccumDx / math.max(segW, 1.0));
                  final rbIdx = rubberbandIdx(rawIdx);
                  final rounded = rawIdx.round().clamp(0, count - 1);
                  if (_lastHapticIdx != rounded) {
                    _lastHapticIdx = rounded;
                    HapticFeedback.selectionClick();
                  }
                  if (reduce) {
                    _posIdx.snap(rawIdx.clamp(0.0, _maxIdx.toDouble()));
                    _bus.notify();
                  } else {
                    _posIdx.retarget(rbIdx, spring: UiUiGlassSprings.segmentedDragged);
                    _ensureTicking();
                  }
                }
              },
              onHorizontalDragUpdate: (details) {
                if (!_dragging) return;
                final reduce = MediaQuery.disableAnimationsOf(context);
                _dragAccumDx += isRtl ? -details.delta.dx : details.delta.dx;
                final rawIdx = _dragStartIdx + (_dragAccumDx / math.max(segW, 1.0));
                final rbIdx = rubberbandIdx(rawIdx);
                final rounded = rawIdx.round().clamp(0, count - 1);
                if (_lastHapticIdx != rounded) {
                  _lastHapticIdx = rounded;
                  HapticFeedback.selectionClick();
                }
                if (reduce) {
                  _posIdx.snap(rawIdx.clamp(0.0, _maxIdx.toDouble()));
                  _bus.notify();
                } else {
                  _posIdx.retarget(rbIdx, spring: UiUiGlassSprings.segmentedDragged);
                  _ensureTicking();
                }
              },
              onHorizontalDragEnd: (details) {
                if (!_dragging) return;
                _dragging = false;
                _lastHapticIdx = null;
                final reduce = MediaQuery.disableAnimationsOf(context);
                final rawVx = details.primaryVelocity ?? 0.0;
                final vxSeg = segW > 0 ? ((isRtl ? -rawVx : rawVx) / segW) : 0.0;
                final projected = (_posIdx.target + vxSeg * 0.065).round().clamp(0, count - 1);
                if (reduce) {
                  _stopTicker();
                  _posIdx.snap(projected.toDouble());
                  _lens.forceUnlift();
                  _bus.notify();
                } else {
                  if (vxSeg.abs() > 0.2) {
                    _posIdx.velocity = vxSeg.clamp(-8.0, 8.0);
                  }
                  _posIdx.retarget(projected.toDouble(), spring: UiUiGlassSprings.segmentedCenter);
                  _lens.setLifted(false, animated: true, reduceMotion: false);
                  _ensureTicking();
                }
                if (projected != safeIdx) {
                  widget.onSelected(projected);
                }
              },
              onHorizontalDragCancel: () {
                if (!_dragging) return;
                _dragging = false;
                _lastHapticIdx = null;
                final reduce = MediaQuery.disableAnimationsOf(context);
                _animateToIndex(safeIdx, reduceMotion: reduce);
                _lens.setLifted(false, animated: true, reduceMotion: reduce);
              },
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: widget.bgColor,
                  shape: const StadiumBorder(),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(_pad),
                  child: ListenableBuilder(
                    listenable: _merged,
                    builder: (context, labelsRow) {
                      final cur = _posIdx.position;
                      final visualCur = isRtl ? (_maxIdx - cur) : cur;
                      final lift = _lens.liftProgress;
                      final exp = _lens.expansionProgress;
                      final isSolid = widget.tier == GrassBagGlassTier.solid;
                      final restingAlpha = isSolid ? 1.0 : (1.0 - lift).clamp(0.0, 1.0);

                      // Exact UiUi SegmentedControl lifted lens outset: expands boldly around
                      // the segment so the crystal glass lens visibly refracts underlying text!
                      final outsetX = isSolid ? 0.0 : (10.0 * exp);
                      final outsetY = isSolid ? 0.0 : (7.0 * exp);
                      final lensLeft = segW * visualCur - outsetX;
                      final lensTop = -outsetY;
                      final lensW = math.max(12.0, segW + outsetX * 2.0);
                      final lensH = math.max(12.0, pillH + outsetY * 2.0);

                      return Stack(
                        clipBehavior: Clip.none,
                        children: [
                          // Layer 1: Calm resting indicator pill BEHIND labels (0 GPU shaders at rest!)
                          if (restingAlpha > 0.01)
                            Positioned(
                              left: segW * visualCur,
                              top: 0,
                              bottom: 0,
                              width: segW,
                              child: DecoratedBox(
                                decoration: ShapeDecoration(
                                  color: widget.indicatorColor.withValues(
                                    alpha: widget.indicatorColor.a * restingAlpha,
                                  ),
                                  shape: StadiumBorder(
                                    side: t.isDark
                                        ? BorderSide(
                                            color: Colors.white.withValues(alpha: 0.14 * restingAlpha),
                                            width: 0.6,
                                          )
                                        : BorderSide.none,
                                  ),
                                  shadows: [
                                    BoxShadow(
                                      color: Colors.black.withValues(
                                        alpha: (t.isDark ? 0.24 : 0.11) * restingAlpha,
                                      ),
                                      blurRadius: 5.5,
                                      offset: const Offset(0, 1.5),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          // Layer 2: Crisp segment labels
                          labelsRow!,
                          // Layer 3: Lifted crystal-clear UiUi LiquidLens ON TOP of labels
                          // during press/drag/tap — refracting the text directly beneath your finger!
                          if (!isSolid && lift > 0.005)
                            Positioned(
                              left: lensLeft,
                              top: lensTop,
                              width: lensW,
                              height: lensH,
                              child: IgnorePointer(
                                child: widget.tier == GrassBagGlassTier.frosted
                                    ? DecoratedBox(
                                        decoration: ShapeDecoration(
                                          color: Colors.white.withValues(
                                            alpha: (t.isDark ? 0.16 : 0.34) * lift,
                                          ),
                                          shape: StadiumBorder(
                                            side: BorderSide(
                                              color: Colors.white.withValues(
                                                alpha: (t.isDark ? 0.42 : 0.85) * lift,
                                              ),
                                              width: 1.0,
                                            ),
                                          ),
                                          shadows: [
                                            BoxShadow(
                                              color: Colors.black.withValues(
                                                alpha: (t.isDark ? 0.24 : 0.10) * lift,
                                              ),
                                              blurRadius: 10.0 * lift,
                                              offset: Offset(0, 2.5 * lift),
                                            ),
                                          ],
                                        ),
                                      )
                                    : KyantLiquidGlass(
                                        style: KyantLiquidGlassStyle.liftedLens(
                                          t,
                                          pressProgress: lift,
                                          baseRefractionHeight: 10.5,
                                          baseRefractionAmount: 19.0,
                                          opticalStrength: widget.opticalStrength,
                                          reduceDispersion: widget.reduceDispersion,
                                          meltWhiteSurface: false,
                                          highlightKind: KyantHighlightKind.defaultSpecular,
                                        ),
                                        isCapsule: true,
                                        markAsGlassAncestor: false,
                                        child: const SizedBox.expand(),
                                      ),
                              ),
                            ),
                        ],
                      );
                    },
                    child: Row(
                      children: [
                        for (var i = 0; i < count; i++)
                          Expanded(
                            child: Semantics(
                              button: true,
                              selected: i == safeIdx,
                              label: widget.labels[i],
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () {
                                  if (i == safeIdx) return;
                                  final reduce = MediaQuery.disableAnimationsOf(context);
                                  HapticFeedback.selectionClick();
                                  _animateToIndex(i, reduceMotion: reduce, pulseLens: true);
                                  widget.onSelected(i);
                                },
                                child: Center(
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 4),
                                    child: Text(
                                      widget.labels[i],
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: i == safeIdx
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
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
