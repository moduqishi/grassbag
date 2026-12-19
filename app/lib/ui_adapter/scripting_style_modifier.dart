import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../theme/grassbag_glass.dart';
import '../theme/grassbag_ios27_primitives.dart';
import '../theme/grassbag_theme.dart';
import 'flutter_impeller_backend.dart';
import 'mini_app_theme.dart';
import 'scripting_navigation_shell.dart';

/// Whitelisted surface material modes accepted by `style={{ surfaceStyle: ... }}`.
enum ScriptingStyleSurfaceMode {
  glass,
  frosted,
  solid,
  outlined,
  transparent;

  static ScriptingStyleSurfaceMode? tryParse(Object? raw) {
    if (raw is ScriptingStyleSurfaceMode) return raw;
    if (raw is! String) return null;
    final key = raw
        .trim()
        .toLowerCase()
        .replaceAll('_', '')
        .replaceAll('-', '')
        .replaceAll(' ', '');
    return switch (key) {
      'glass' || 'liquidglass' || 'ios27liquidglass' =>
        ScriptingStyleSurfaceMode.glass,
      'frosted' || 'blur' || 'translucent' => ScriptingStyleSurfaceMode.frosted,
      'solid' || 'opaque' || 'filled' => ScriptingStyleSurfaceMode.solid,
      'outlined' || 'outline' || 'bordered' || 'flat' =>
        ScriptingStyleSurfaceMode.outlined,
      'transparent' || 'clear' || 'none' =>
        ScriptingStyleSurfaceMode.transparent,
      _ => null,
    };
  }
}

/// Immutable, safely clamped snapshot of a Scripting JSX `style={{ ... }}` map.
///
/// Every numeric property is finite-checked and clamped within safe bounds,
/// preventing `NaN`, `Infinity`, negative radii, inverted `BoxConstraints`,
/// or invalid color tokens from ever crashing the widget tree.
@immutable
class ScriptingStyleSpec {
  const ScriptingStyleSpec({
    this.padding,
    this.margin,
    this.width,
    this.height,
    this.minWidth,
    this.minHeight,
    this.maxWidth,
    this.maxHeight,
    this.borderRadius,
    this.backgroundColor,
    this.borderColor,
    this.borderWidth,
    this.opacity,
    this.elevation,
    this.surfaceStyle,
    this.glassBlur,
    this.glassOpacity,
    this.shadows,
    this.alignment,
    this.alignSelf,
    this.aspectRatio,
    this.textColor,
    this.fontSize,
    this.fontWeight,
    this.fontFamily,
    this.letterSpacing,
    this.lineHeight,
    this.fontStyle,
    this.decoration,
    this.monospacedDigit = false,
  });

  final EdgeInsets? padding;
  final EdgeInsets? margin;
  final double? width;
  final double? height;
  final double? minWidth;
  final double? minHeight;
  final double? maxWidth;
  final double? maxHeight;
  final BorderRadius? borderRadius;
  final Color? backgroundColor;
  final Color? borderColor;
  final double? borderWidth;
  final double? opacity;
  final double? elevation;
  final ScriptingStyleSurfaceMode? surfaceStyle;
  final double? glassBlur;
  final double? glassOpacity;
  final List<BoxShadow>? shadows;
  final AlignmentGeometry? alignment;
  final AlignmentGeometry? alignSelf;
  final double? aspectRatio;
  final Color? textColor;
  final double? fontSize;
  final FontWeight? fontWeight;
  final String? fontFamily;
  final double? letterSpacing;
  final double? lineHeight;
  final FontStyle? fontStyle;
  final TextDecoration? decoration;
  final bool monospacedDigit;

  bool get isEmpty =>
      padding == null &&
      margin == null &&
      width == null &&
      height == null &&
      minWidth == null &&
      minHeight == null &&
      maxWidth == null &&
      maxHeight == null &&
      borderRadius == null &&
      backgroundColor == null &&
      borderColor == null &&
      borderWidth == null &&
      opacity == null &&
      elevation == null &&
      surfaceStyle == null &&
      glassBlur == null &&
      glassOpacity == null &&
      shadows == null &&
      alignment == null &&
      alignSelf == null &&
      aspectRatio == null &&
      textColor == null &&
      fontSize == null &&
      fontWeight == null &&
      fontFamily == null &&
      letterSpacing == null &&
      lineHeight == null &&
      fontStyle == null &&
      decoration == null &&
      !monospacedDigit;

  bool get hasTextOverrides =>
      textColor != null ||
      fontSize != null ||
      fontWeight != null ||
      fontFamily != null ||
      letterSpacing != null ||
      lineHeight != null ||
      fontStyle != null ||
      decoration != null ||
      monospacedDigit;

  bool get hasBoxVisuals =>
      surfaceStyle != null ||
      backgroundColor != null ||
      borderColor != null ||
      (borderWidth != null && borderWidth! > 0) ||
      borderRadius != null ||
      (elevation != null && elevation! > 0) ||
      (shadows != null && shadows!.isNotEmpty) ||
      glassBlur != null ||
      glassOpacity != null;
}

/// Unified, crash-proof `style={{ ... }}` override pipeline for GrassBag
/// Scripting Mini-Apps.
///
/// Honors [MiniAppThemeScope], [GrassBagIos27Style], `highContrast`,
/// `reduceTransparency`, and [GrassBagGlassTier.solid] guardrails while
/// allowing surgical local overrides on any Scripting view.
abstract final class ScriptingStyleModifier {
  /// Safe clamp bounds enforced on all incoming JSX `style` objects.
  static const double kMinGlassBlur = 0.0;
  static const double kMaxGlassBlur = 40.0;
  static const double kMinGlassOpacity = 0.0;
  static const double kMaxGlassOpacity = 1.0;
  static const double kMaxDimension = 4096.0;
  static const double kMaxSpacing = 256.0;
  static const double kMaxBorderRadius = 999.0;
  static const double kMaxBorderWidth = 12.0;
  static const double kMaxElevation = 24.0;
  static const double kMinAspectRatio = 0.1;
  static const double kMaxAspectRatio = 10.0;
  static const double kMinFontSize = 8.0;
  static const double kMaxFontSize = 96.0;

  /// Parses an untrusted JSX `style` prop into a validated [ScriptingStyleSpec].
  ///
  /// Returns `null` when [rawStyle] is not a [Map] (e.g. legacy string styles
  /// such as `<Picker style="menu" />` or `<ProgressView style="linear" />`)
  /// or contains no valid whitelisted keys.
  static ScriptingStyleSpec? parse(
    Object? rawStyle, {
    required GrassBagIos27Style iosStyle,
    required GrassBagTokens tokens,
    GrassBagGlassTier? tier,
  }) {
    if (rawStyle is! Map) return null;
    if (rawStyle.isEmpty) return null;

    final padding = _parseEdgeInsetsFromStyle(rawStyle, prefix: 'padding');
    final margin = _parseEdgeInsetsFromStyle(rawStyle, prefix: 'margin');

    final width = _parseDimension(rawStyle['width']);
    final height = _parseDimension(rawStyle['height']);
    final minWidth = _parseDimension(rawStyle['minWidth'], allowZero: true);
    final minHeight = _parseDimension(rawStyle['minHeight'], allowZero: true);
    final rawMaxWidth = _parseDimension(rawStyle['maxWidth']);
    final rawMaxHeight = _parseDimension(rawStyle['maxHeight']);

    final maxWidth = (rawMaxWidth != null && minWidth != null)
        ? math.max(minWidth, rawMaxWidth)
        : rawMaxWidth;
    final maxHeight = (rawMaxHeight != null && minHeight != null)
        ? math.max(minHeight, rawMaxHeight)
        : rawMaxHeight;

    final borderRadius = _parseBorderRadius(rawStyle['borderRadius']);
    final backgroundColor = _resolveStyleColor(
      rawStyle['backgroundColor'],
      iosStyle: iosStyle,
      tokens: tokens,
    );
    final borderColor = _resolveStyleColor(
      rawStyle['borderColor'],
      iosStyle: iosStyle,
      tokens: tokens,
    );
    final borderWidth = _parseClampedFinite(
      rawStyle['borderWidth'],
      min: 0.0,
      max: kMaxBorderWidth,
    );
    final opacity = _parseClampedFinite(
      rawStyle['opacity'],
      min: 0.0,
      max: 1.0,
    );
    final elevation = _parseClampedFinite(
      rawStyle['elevation'],
      min: 0.0,
      max: kMaxElevation,
    );
    final surfaceStyle =
        ScriptingStyleSurfaceMode.tryParse(rawStyle['surfaceStyle']);
    final glassBlur = _parseClampedFinite(
      rawStyle['glassBlur'],
      min: kMinGlassBlur,
      max: kMaxGlassBlur,
    );
    final glassOpacity = _parseClampedFinite(
      rawStyle['glassOpacity'],
      min: kMinGlassOpacity,
      max: kMaxGlassOpacity,
    );
    final shadows = _parseShadows(
      rawStyle['shadow'],
      elevation: elevation,
      iosStyle: iosStyle,
      tokens: tokens,
      tier: tier,
    );
    final alignment = _parseAlignment(rawStyle['alignment']);
    final alignSelf = _parseAlignSelf(rawStyle['alignSelf']);
    final aspectRatio = _parseAspectRatio(rawStyle['aspectRatio']);

    final textColor = _resolveStyleColor(
      rawStyle['color'],
      iosStyle: iosStyle,
      tokens: tokens,
    );
    final fontSize = _parseClampedFinite(
      rawStyle['fontSize'],
      min: kMinFontSize,
      max: kMaxFontSize,
      rejectNonPositive: true,
    );
    final fontWeight = _parseFontWeight(rawStyle['fontWeight']) ??
        (rawStyle['bold'] == true ? FontWeight.w700 : null);
    final fontFamily = _parseFontFamily(rawStyle['fontFamily'] ?? rawStyle['fontDesign']);
    final letterSpacing = _parseClampedFinite(
      rawStyle['letterSpacing'] ?? rawStyle['tracking'] ?? rawStyle['kerning'],
      min: -10.0,
      max: 32.0,
    );
    final lineSpacingVal = _parseClampedFinite(
      rawStyle['lineSpacing'],
      min: 0.0,
      max: 64.0,
    );
    final rawLineHeight = _parseClampedFinite(
      rawStyle['lineHeight'],
      min: 0.8,
      max: 4.0,
    );
    final lineHeight = rawLineHeight ??
        (lineSpacingVal != null
            ? (1.0 + lineSpacingVal / math.max(10.0, fontSize ?? 17.0))
            : null);
    final fontStyle = rawStyle['italic'] == true ||
            rawStyle['fontStyle']?.toString().trim().toLowerCase() == 'italic'
        ? FontStyle.italic
        : null;
    final decorations = <TextDecoration>[
      if (rawStyle['underline'] == true) TextDecoration.underline,
      if (rawStyle['strikethrough'] == true) TextDecoration.lineThrough,
    ];
    final decoration = decorations.isEmpty
        ? null
        : (decorations.length == 1
            ? decorations.first
            : TextDecoration.combine(decorations));
    final monospacedDigit = rawStyle['monospacedDigit'] == true;

    final spec = ScriptingStyleSpec(
      padding: padding,
      margin: margin,
      width: width,
      height: height,
      minWidth: minWidth,
      minHeight: minHeight,
      maxWidth: maxWidth,
      maxHeight: maxHeight,
      borderRadius: borderRadius,
      backgroundColor: backgroundColor,
      borderColor: borderColor,
      borderWidth: borderWidth,
      opacity: opacity,
      elevation: elevation,
      surfaceStyle: surfaceStyle,
      glassBlur: glassBlur,
      glassOpacity: glassOpacity,
      shadows: shadows,
      alignment: alignment,
      alignSelf: alignSelf,
      aspectRatio: aspectRatio,
      textColor: textColor,
      fontSize: fontSize,
      fontWeight: fontWeight,
      fontFamily: fontFamily,
      letterSpacing: letterSpacing,
      lineHeight: lineHeight,
      fontStyle: fontStyle,
      decoration: decoration,
      monospacedDigit: monospacedDigit,
    );

    return spec.isEmpty ? null : spec;
  }

  /// Applies a validated `style={{ ... }}` override map around [child].
  ///
  /// Non-map values (including `null` or string enum styles) are ignored
  /// silently so existing SwiftUI / Scripting controls stay unaffected.
  static Widget apply(
    BuildContext context, {
    required Widget child,
    required Object? rawStyle,
    required GrassBagGlassTier tier,
  }) {
    if (rawStyle is! Map || rawStyle.isEmpty) return child;
    final tokens = GrassBagTokens.of(context);
    final iosStyle = GrassBagIos27Style.of(context);
    final spec = parse(rawStyle, iosStyle: iosStyle, tokens: tokens, tier: tier);
    if (spec == null) return child;

    var w = child;

    // 1. Optional inherited text overrides (color / fontSize / fontWeight / fontFamily / typography)
    if (spec.hasTextOverrides) {
      w = DefaultTextStyle.merge(
        style: TextStyle(
          color: spec.textColor,
          fontSize: spec.fontSize,
          fontWeight: spec.fontWeight,
          fontFamily: spec.fontFamily,
          letterSpacing: spec.letterSpacing,
          height: spec.lineHeight,
          fontStyle: spec.fontStyle,
          decoration: spec.decoration,
          fontFeatures: spec.monospacedDigit
              ? const [FontFeature.tabularFigures()]
              : null,
        ),
        child: w,
      );
    }

    // 2. Inner padding
    if (spec.padding != null) {
      w = Padding(padding: spec.padding!, child: w);
    }

    // 3. Inner content alignment
    if (spec.alignment != null) {
      w = Align(alignment: spec.alignment!, child: w);
    }

    // 4. Surface material / background / border / radius / shadow decoration
    if (spec.hasBoxVisuals) {
      w = _applySurfaceDecoration(
        context,
        child: w,
        spec: spec,
        iosStyle: iosStyle,
        tier: tier,
      );
    }

    // 5. Width / height / min-max BoxConstraints
    if (spec.width != null ||
        spec.height != null ||
        spec.minWidth != null ||
        spec.minHeight != null ||
        spec.maxWidth != null ||
        spec.maxHeight != null) {
      final minW = spec.width ?? spec.minWidth ?? 0.0;
      final maxW = spec.width ?? spec.maxWidth ?? double.infinity;
      final minH = spec.height ?? spec.minHeight ?? 0.0;
      final maxH = spec.height ?? spec.maxHeight ?? double.infinity;
      final safeMaxW = maxW.isFinite ? math.max(minW, maxW) : double.infinity;
      final safeMaxH = maxH.isFinite ? math.max(minH, maxH) : double.infinity;
      w = ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: minW,
          maxWidth: safeMaxW,
          minHeight: minH,
          maxHeight: safeMaxH,
        ),
        child: w,
      );
    }

    // 6. Aspect ratio (skipped if both explicit width and height already fix ratio)
    if (spec.aspectRatio != null &&
        !(spec.width != null && spec.height != null)) {
      w = AspectRatio(aspectRatio: spec.aspectRatio!, child: w);
    }

    // 7. Opacity
    if (spec.opacity != null && spec.opacity! < 1.0) {
      w = Opacity(opacity: spec.opacity!, child: w);
    }

    // 8. Outer margin
    if (spec.margin != null) {
      w = Padding(padding: spec.margin!, child: w);
    }

    // 9. Self alignment within parent slot
    if (spec.alignSelf != null) {
      w = Align(alignment: spec.alignSelf!, child: w);
    }

    return w;
  }

  static Widget _applySurfaceDecoration(
    BuildContext context, {
    required Widget child,
    required ScriptingStyleSpec spec,
    required GrassBagIos27Style iosStyle,
    required GrassBagGlassTier tier,
  }) {
    final mode = spec.surfaceStyle;
    final defaultRad = iosStyle.miniTheme?.radii.md ?? 16.0;
    final effectiveBorderRadius = spec.borderRadius ??
        (mode != null ? BorderRadius.circular(defaultRad) : BorderRadius.zero);
    final hasRadius = effectiveBorderRadius != BorderRadius.zero;

    final bool requestsGlass = mode == ScriptingStyleSurfaceMode.glass ||
        mode == ScriptingStyleSurfaceMode.frosted ||
        (mode == null && (spec.glassBlur != null || spec.glassOpacity != null));

    final bool allowGlass = requestsGlass &&
        !iosStyle.highContrast &&
        !iosStyle.reduceTransparency &&
        tier != GrassBagGlassTier.solid;

    final bool suppressShadows = iosStyle.isDark ||
        iosStyle.highContrast ||
        iosStyle.reduceTransparency ||
        tier == GrassBagGlassTier.solid ||
        iosStyle.glassTier == GrassBagGlassTier.solid;
    final List<BoxShadow>? effectiveShadows =
        suppressShadows || spec.shadows == null || spec.shadows!.isEmpty
            ? null
            : spec.shadows;

    final resolvedBorderWidth = spec.borderWidth ??
        (spec.borderColor != null
            ? math.max(iosStyle.highContrast ? 1.0 : 0.5, iosStyle.borderWidth)
            : (mode == ScriptingStyleSurfaceMode.outlined ||
                    mode == ScriptingStyleSurfaceMode.solid ||
                    requestsGlass
                ? (iosStyle.highContrast ? 1.0 : 0.5)
                : 0.0));

    final resolvedBorderColor = spec.borderColor ??
        (iosStyle.highContrast
            ? iosStyle.borderStrong
            : (iosStyle.isDark
                ? Colors.white.withValues(alpha: 0.08)
                : Colors.black.withValues(alpha: 0.06)));

    final borderSide = resolvedBorderWidth > 0
        ? BorderSide(color: resolvedBorderColor, width: resolvedBorderWidth)
        : BorderSide.none;

    if (allowGlass) {
      final shellTheme = resolveMiniAppShellTheme(context, tier: tier);
      final bool isFrosted = mode == ScriptingStyleSurfaceMode.frosted ||
          tier == GrassBagGlassTier.frosted;
      final sigma = spec.glassBlur ??
          (isFrosted
              ? (iosStyle.isDark ? 20.0 : 18.0)
              : shellTheme.surface.glassBlur.clamp(12.0, 26.0));
      final defaultAlpha = isFrosted
          ? (iosStyle.isDark ? 0.68 : 0.78)
          : (iosStyle.isDark ? 0.38 : 0.48);
      final effectiveAlpha =
          (spec.glassOpacity ?? defaultAlpha).clamp(0.0, 1.0);

      final isUniformRadius =
          effectiveBorderRadius.topLeft == effectiveBorderRadius.topRight &&
              effectiveBorderRadius.topLeft == effectiveBorderRadius.bottomLeft &&
              effectiveBorderRadius.topLeft == effectiveBorderRadius.bottomRight;

      // Route standard Liquid `surfaceStyle: 'glass'` through GrassBag's
      // authentic hardware Liquid Glass engine (Android Impeller Kyant0 /
      // Web PR #167 / iOS paraxial) with `clearGlass: true`, zero dark
      // outer shadows, and zero harsh wireframe borders.
      if (isUniformRadius &&
          spec.borderColor == null &&
          spec.borderWidth == null &&
          !isFrosted) {
        final uniformRadius = effectiveBorderRadius.topLeft.x;
        final glassTint = spec.backgroundColor != null
            ? (spec.glassOpacity != null
                ? spec.backgroundColor!.withValues(alpha: effectiveAlpha)
                : spec.backgroundColor!)
            : null;
        return GrassBagGlass(
          tier: GrassBagGlassTier.liquid,
          borderRadius: uniformRadius,
          elevated: false,
          clearGlass: true,
          tintColor: glassTint,
          clipBehavior: Clip.antiAlias,
          child: child,
        );
      }

      // Optical inner lining tint for Frosted and non-uniform-radius Liquid paths.
      final Color baseTint = spec.backgroundColor != null
          ? (spec.glassOpacity != null
              ? spec.backgroundColor!.withValues(alpha: effectiveAlpha)
              : spec.backgroundColor!)
          : (iosStyle.isDark
              ? Color.lerp(
                  iosStyle.surfaceSolid,
                  Colors.white,
                  isFrosted ? 0.08 : 0.10,
                )!
                  .withValues(alpha: effectiveAlpha)
              : (isFrosted ? const Color(0xFFFBFBFF) : Colors.white)
                  .withValues(alpha: effectiveAlpha));

      // Three-tier hairline optical border (explicit user borders take precedence).
      final BorderSide opticalBorder =
          spec.borderColor != null || spec.borderWidth != null
              ? borderSide
              : (isFrosted
                  ? BorderSide(
                      color: iosStyle.isDark
                          ? Colors.white.withValues(alpha: 0.12)
                          : Colors.black.withValues(alpha: 0.07),
                      width: 0.5,
                    )
                  : BorderSide(
                      color: iosStyle.isDark
                          ? Colors.white.withValues(alpha: 0.16)
                          : Colors.white.withValues(alpha: 0.72),
                      width: 0.5,
                    ));

      Widget glassInner = DecoratedBox(
        decoration: ShapeDecoration(
          color: baseTint,
          shape: RoundedSuperellipseBorder(
            borderRadius: effectiveBorderRadius,
            side: opticalBorder,
          ),
        ),
        child: child,
      );

      if (sigma > 0.1) {
        glassInner = BackdropFilter(
          filter: ui.ImageFilter.blur(
            sigmaX: sigma,
            sigmaY: sigma,
            tileMode: ui.TileMode.clamp,
          ),
          child: glassInner,
        );
      }

      Widget clipped = hasRadius
          ? ClipRSuperellipse(
              borderRadius: effectiveBorderRadius,
              child: glassInner,
            )
          : ClipRect(child: glassInner);

      // Light-mode only ultra-soft outer contact shadow punched out strictly
      // outside the glass contour so translucent interiors never look muddy.
      if (effectiveShadows != null) {
        final shadowShape = RoundedSuperellipseBorder(
          borderRadius: effectiveBorderRadius,
        );
        clipped = Stack(
          fit: StackFit.passthrough,
          clipBehavior: Clip.none,
          children: [
            Positioned.fill(
              child: IgnorePointer(
                child: ClipPath(
                  clipper: _OutsideShapeShadowClipper(shape: shadowShape),
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      shape: shadowShape,
                      shadows: effectiveShadows,
                    ),
                  ),
                ),
              ),
            ),
            clipped,
          ],
        );
      }
      return clipped;
    }

    // Solid / Outlined / Transparent / Guardrail-degraded rendering
    Color? fillColor;
    if (mode == ScriptingStyleSurfaceMode.transparent) {
      fillColor = spec.backgroundColor ?? Colors.transparent;
    } else if (spec.backgroundColor != null) {
      fillColor = (mode == ScriptingStyleSurfaceMode.solid &&
              spec.backgroundColor!.a < 1.0)
          ? Color.alphaBlend(spec.backgroundColor!, iosStyle.surfaceSolid)
          : spec.backgroundColor;
    } else if (mode == ScriptingStyleSurfaceMode.solid ||
        mode == ScriptingStyleSurfaceMode.outlined ||
        requestsGlass) {
      fillColor = iosStyle.surfaceSolid;
    }

    Widget content = child;
    if (hasRadius) {
      content = ClipRSuperellipse(
        borderRadius: effectiveBorderRadius,
        child: content,
      );
    }

    return DecoratedBox(
      decoration: ShapeDecoration(
        color: fillColor,
        shape: RoundedSuperellipseBorder(
          borderRadius: effectiveBorderRadius,
          side: borderSide,
        ),
        shadows: effectiveShadows,
      ),
      child: content,
    );
  }

  // ---------------------------------------------------------------------------
  // Safe Parsing & Clamping Helpers
  // ---------------------------------------------------------------------------

  static double? _rawFiniteDouble(Object? raw) {
    if (raw == null || raw is bool) return null;
    double? parsed;
    if (raw is num) {
      parsed = raw.toDouble();
    } else if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return null;
      final normalized =
          trimmed.endsWith('px') ? trimmed.substring(0, trimmed.length - 2) : trimmed;
      parsed = double.tryParse(normalized.trim());
    }
    if (parsed == null || !parsed.isFinite) return null;
    return parsed;
  }

  static double? _parseClampedFinite(
    Object? raw, {
    required double min,
    required double max,
    bool rejectNonPositive = false,
  }) {
    final v = _rawFiniteDouble(raw);
    if (v == null) return null;
    if (rejectNonPositive && v <= 0.0) return null;
    return v.clamp(min, max).toDouble();
  }

  static double? _parseDimension(Object? raw, {bool allowZero = false}) {
    final v = _rawFiniteDouble(raw);
    if (v == null) return null;
    if (v < 0.0) return null;
    if (!allowZero && v == 0.0) return null;
    return v.clamp(0.0, kMaxDimension).toDouble();
  }

  static double? _parseAspectRatio(Object? raw) {
    if (raw is Map) {
      return _parseClampedFinite(
        raw['ratio'] ?? raw['aspectRatio'],
        min: kMinAspectRatio,
        max: kMaxAspectRatio,
        rejectNonPositive: true,
      );
    }
    return _parseClampedFinite(
      raw,
      min: kMinAspectRatio,
      max: kMaxAspectRatio,
      rejectNonPositive: true,
    );
  }

  static EdgeInsets? _parseEdgeInsetsFromStyle(
    Map style, {
    required String prefix,
  }) {
    double? left;
    double? right;
    double? top;
    double? bottom;

    void setAll(double v) {
      left = v;
      right = v;
      top = v;
      bottom = v;
    }

    final base = style[prefix];
    final baseNum = _parseClampedFinite(base, min: 0.0, max: kMaxSpacing);
    if (baseNum != null) {
      setAll(baseNum);
    } else if (base is Map) {
      final all = _parseClampedFinite(base['all'], min: 0.0, max: kMaxSpacing);
      if (all != null) setAll(all);
      final h = _parseClampedFinite(
        base['horizontal'],
        min: 0.0,
        max: kMaxSpacing,
      );
      final v = _parseClampedFinite(
        base['vertical'],
        min: 0.0,
        max: kMaxSpacing,
      );
      if (h != null) {
        left = h;
        right = h;
      }
      if (v != null) {
        top = v;
        bottom = v;
      }
      left = _parseClampedFinite(
            base['left'] ?? base['leading'],
            min: 0.0,
            max: kMaxSpacing,
          ) ??
          left;
      right = _parseClampedFinite(
            base['right'] ?? base['trailing'],
            min: 0.0,
            max: kMaxSpacing,
          ) ??
          right;
      top = _parseClampedFinite(base['top'], min: 0.0, max: kMaxSpacing) ?? top;
      bottom = _parseClampedFinite(
            base['bottom'],
            min: 0.0,
            max: kMaxSpacing,
          ) ??
          bottom;
    }

    final hDirect = _parseClampedFinite(
      style['${prefix}Horizontal'],
      min: 0.0,
      max: kMaxSpacing,
    );
    if (hDirect != null) {
      left = hDirect;
      right = hDirect;
    }
    final vDirect = _parseClampedFinite(
      style['${prefix}Vertical'],
      min: 0.0,
      max: kMaxSpacing,
    );
    if (vDirect != null) {
      top = vDirect;
      bottom = vDirect;
    }
    left = _parseClampedFinite(
          style['${prefix}Left'] ?? style['${prefix}Leading'],
          min: 0.0,
          max: kMaxSpacing,
        ) ??
        left;
    right = _parseClampedFinite(
          style['${prefix}Right'] ?? style['${prefix}Trailing'],
          min: 0.0,
          max: kMaxSpacing,
        ) ??
        right;
    top = _parseClampedFinite(
          style['${prefix}Top'],
          min: 0.0,
          max: kMaxSpacing,
        ) ??
        top;
    bottom = _parseClampedFinite(
          style['${prefix}Bottom'],
          min: 0.0,
          max: kMaxSpacing,
        ) ??
        bottom;

    if (left == null && right == null && top == null && bottom == null) {
      return null;
    }
    return EdgeInsets.fromLTRB(
      left ?? 0.0,
      top ?? 0.0,
      right ?? 0.0,
      bottom ?? 0.0,
    );
  }

  static BorderRadius? _parseBorderRadius(Object? raw) {
    if (raw == null || raw is bool) return null;
    final single = _parseClampedFinite(raw, min: 0.0, max: kMaxBorderRadius);
    if (single != null) {
      return BorderRadius.circular(single);
    }
    if (raw is Map) {
      final tl = _parseClampedFinite(
            raw['topLeft'] ?? raw['topLeading'],
            min: 0.0,
            max: kMaxBorderRadius,
          ) ??
          0.0;
      final tr = _parseClampedFinite(
            raw['topRight'] ?? raw['topTrailing'],
            min: 0.0,
            max: kMaxBorderRadius,
          ) ??
          0.0;
      final bl = _parseClampedFinite(
            raw['bottomLeft'] ?? raw['bottomLeading'],
            min: 0.0,
            max: kMaxBorderRadius,
          ) ??
          0.0;
      final br = _parseClampedFinite(
            raw['bottomRight'] ?? raw['bottomTrailing'],
            min: 0.0,
            max: kMaxBorderRadius,
          ) ??
          0.0;
      return BorderRadius.only(
        topLeft: Radius.circular(tl),
        topRight: Radius.circular(tr),
        bottomLeft: Radius.circular(bl),
        bottomRight: Radius.circular(br),
      );
    }
    return null;
  }

  static Color? _resolveStyleColor(
    Object? raw, {
    required GrassBagIos27Style iosStyle,
    required GrassBagTokens tokens,
  }) {
    if (raw == null || raw is bool) return null;
    if (raw is Color) return raw;
    if (raw is! String) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    final key = trimmed
        .toLowerCase()
        .replaceAll('_', '')
        .replaceAll('-', '')
        .replaceAll(' ', '');
    final semantic = switch (key) {
      'primary' || 'accent' => iosStyle.primary,
      'primarysoft' || 'accentsoft' => iosStyle.primarySoft,
      'onprimary' => iosStyle.onPrimary,
      'surface' || 'card' => iosStyle.surface,
      'surfacesolid' => iosStyle.surfaceSolid,
      'surfacesecondary' || 'fill' => iosStyle.surfaceSecondary,
      'background' || 'bg' || 'canvas' => iosStyle.background,
      'border' || 'separator' => iosStyle.border,
      'borderstrong' => iosStyle.borderStrong,
      'text' || 'foreground' => iosStyle.text,
      'textsecondary' || 'secondary' => iosStyle.textSecondary,
      'textmuted' || 'muted' => iosStyle.textMuted,
      'ok' || 'success' => iosStyle.ok,
      'oksoft' || 'successsoft' => iosStyle.okSoft,
      'warn' || 'warning' => iosStyle.warn,
      'warnsoft' || 'warningsoft' => iosStyle.warnSoft,
      'error' || 'danger' => iosStyle.error,
      'errorsoft' || 'dangersoft' => iosStyle.errorSoft,
      'transparent' || 'clear' => Colors.transparent,
      _ => null,
    };
    if (semantic != null) return semantic;

    return MiniAppThemeColorUtils.parseColor(trimmed, isDark: iosStyle.isDark) ??
        GrassBagUiAdapter.resolveColor(trimmed, tokens);
  }

  static List<BoxShadow>? _parseShadows(
    Object? rawShadow, {
    required double? elevation,
    required GrassBagIos27Style iosStyle,
    required GrassBagTokens tokens,
    GrassBagGlassTier? tier,
  }) {
    final effectiveTier = tier ?? iosStyle.glassTier;
    // Suppress outer shadows completely in dark mode, high contrast,
    // reduce transparency, and solid tier to keep surfaces crisp and clean.
    if (iosStyle.isDark ||
        iosStyle.highContrast ||
        iosStyle.reduceTransparency ||
        effectiveTier == GrassBagGlassTier.solid) {
      return null;
    }
    if (rawShadow == false) return null;
    if (rawShadow is String) {
      final key = rawShadow.trim().toLowerCase();
      if (key == 'none' || key == 'off' || key == 'false') return null;
      final level = switch (key) {
        'sm' || 'small' || 'subtle' => 3.0,
        'md' || 'medium' || 'default' => 8.0,
        'lg' || 'large' || 'elevated' => 14.0,
        _ => null,
      };
      if (level != null) return _neutralElevationShadow(level, iosStyle.isDark);
    } else if (rawShadow == true) {
      return _neutralElevationShadow(elevation ?? 8.0, iosStyle.isDark);
    } else if (rawShadow is Map) {
      final blur = _parseClampedFinite(
            rawShadow['blurRadius'] ?? rawShadow['radius'] ?? rawShadow['blur'],
            min: 0.0,
            max: 48.0,
          ) ??
          14.0;
      final spread = _parseClampedFinite(
            rawShadow['spreadRadius'] ?? rawShadow['spread'],
            min: -8.0,
            max: 12.0,
          ) ??
          0.0;
      final dx = _parseClampedFinite(
            rawShadow['x'] ?? rawShadow['offsetX'],
            min: -24.0,
            max: 24.0,
          ) ??
          0.0;
      final dy = _parseClampedFinite(
            rawShadow['y'] ?? rawShadow['offsetY'],
            min: -24.0,
            max: 24.0,
          ) ??
          5.0;
      final col = _resolveStyleColor(
            rawShadow['color'],
            iosStyle: iosStyle,
            tokens: tokens,
          ) ??
          Colors.black.withValues(alpha: 0.08);
      // Clamp light-mode shadow alpha <= 0.12 so shadows stay airy and never muddy.
      final safeCol = col.withValues(alpha: math.min(col.a, 0.12));
      return [
        BoxShadow(
          color: safeCol,
          blurRadius: blur,
          spreadRadius: spread,
          offset: Offset(dx, dy),
        ),
      ];
    }

    if (elevation != null && elevation > 0.0) {
      return _neutralElevationShadow(elevation, iosStyle.isDark);
    }
    return null;
  }

  static List<BoxShadow>? _neutralElevationShadow(double level, bool isDark) {
    if (isDark) return null;
    final clamped = level.clamp(0.5, kMaxElevation).toDouble();
    final primaryAlpha = (0.04 + clamped * 0.0033).clamp(0.04, 0.12).toDouble();
    return [
      BoxShadow(
        color: Colors.black.withValues(alpha: primaryAlpha),
        blurRadius: clamped * 2.0,
        offset: Offset(0, math.min(clamped * 0.5, 10.0)),
      ),
      BoxShadow(
        color: Colors.black.withValues(alpha: 0.025),
        blurRadius: 3.0,
        offset: const Offset(0, 1),
      ),
    ];
  }

  static AlignmentGeometry? _parseAlignment(Object? raw) {
    if (raw is AlignmentGeometry) return raw;
    if (raw is! String) return null;
    final key = raw
        .trim()
        .toLowerCase()
        .replaceAll('_', '')
        .replaceAll('-', '')
        .replaceAll(' ', '');
    return switch (key) {
      'center' => Alignment.center,
      'top' || 'topcenter' => Alignment.topCenter,
      'bottom' || 'bottomcenter' => Alignment.bottomCenter,
      'leading' || 'left' || 'centerleft' || 'start' => Alignment.centerLeft,
      'trailing' || 'right' || 'centerright' || 'end' => Alignment.centerRight,
      'topleading' || 'topleft' => Alignment.topLeft,
      'toptrailing' || 'topright' => Alignment.topRight,
      'bottomleading' || 'bottomleft' => Alignment.bottomLeft,
      'bottomtrailing' || 'bottomright' => Alignment.bottomRight,
      _ => null,
    };
  }

  static AlignmentGeometry? _parseAlignSelf(Object? raw) {
    if (raw is! String) return null;
    final key = raw
        .trim()
        .toLowerCase()
        .replaceAll('_', '')
        .replaceAll('-', '')
        .replaceAll(' ', '');
    return switch (key) {
      'flexstart' || 'start' || 'leading' || 'left' => Alignment.centerLeft,
      'center' => Alignment.center,
      'flexend' || 'end' || 'trailing' || 'right' => Alignment.centerRight,
      _ => null,
    };
  }

  static FontWeight? _parseFontWeight(Object? raw) {
    if (raw is FontWeight) return raw;
    if (raw is num && raw.isFinite) {
      final w = raw.round();
      return switch (w) {
        <= 150 => FontWeight.w100,
        <= 250 => FontWeight.w200,
        <= 350 => FontWeight.w300,
        <= 450 => FontWeight.w400,
        <= 550 => FontWeight.w500,
        <= 650 => FontWeight.w600,
        <= 750 => FontWeight.w700,
        <= 850 => FontWeight.w800,
        _ => FontWeight.w900,
      };
    }
    if (raw is! String) return null;
    final key = raw.trim().toLowerCase();
    return switch (key) {
      'thin' || '100' => FontWeight.w100,
      'extralight' || 'ultralight' || '200' => FontWeight.w200,
      'light' || '300' => FontWeight.w300,
      'normal' || 'regular' || '400' => FontWeight.w400,
      'medium' || '500' => FontWeight.w500,
      'semibold' || 'demibold' || '600' => FontWeight.w600,
      'bold' || '700' => FontWeight.w700,
      'extrabold' || 'heavy' || '800' => FontWeight.w800,
      'black' || '900' => FontWeight.w900,
      _ => null,
    };
  }

  static String? _parseFontFamily(Object? raw) {
    if (raw is! String) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.length > 64) return null;
    final lower = trimmed.toLowerCase();
    if (lower == 'rounded') return 'SF Pro Rounded';
    if (lower == 'monospaced' || lower == 'mono') return 'SF Mono';
    if (lower == 'serif') return 'New York';
    final parsed = MiniAppFontFamily.parseOrNull(trimmed);
    if (parsed != null) return parsed.platformFontFamily;
    return trimmed;
  }
}

/// Clips a light-mode elevation shadow layer strictly outside [shape] so soft
/// contact shadows never bleed through translucent glass interiors.
class _OutsideShapeShadowClipper extends CustomClipper<Path> {
  const _OutsideShapeShadowClipper({required this.shape});

  final ShapeBorder shape;

  @override
  Path getClip(Size size) {
    final rect = Offset.zero & size;
    final outer = rect.inflate(64.0);
    return Path()
      ..fillType = PathFillType.evenOdd
      ..addRect(outer)
      ..addPath(shape.getOuterPath(rect), Offset.zero);
  }

  @override
  bool shouldReclip(covariant _OutsideShapeShadowClipper oldClipper) =>
      oldClipper.shape != shape;
}
