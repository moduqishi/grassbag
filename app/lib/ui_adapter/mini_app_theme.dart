import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../theme/grassbag_theme.dart';

/// Built-in visual style presets for GrassBag Mini-Apps.
///
/// The default preset is [liquidGlass], aligned with GrassBag's approved
/// translucent neutral frosted standard (flat translucent cards, uniform 0.5px
/// hairline borders, zero skeuomorphic top sheen, luminous dark slate canvas).
enum MiniAppThemePreset {
  liquidGlass('液态玻璃'),
  minimalFlat('极简平面'),
  editorial('杂志暖纸'),
  solidNative('经典实色'),
  custom('自定义');

  const MiniAppThemePreset(this.label);

  /// Human-readable localized preset display label.
  final String label;

  /// Parses a JSON string or enum instance into [MiniAppThemePreset], returning
  /// `null` when unrecognized.
  static MiniAppThemePreset? parseOrNull(Object? raw) {
    if (raw is MiniAppThemePreset) return raw;
    if (raw is! String) return null;
    final key = _normalizeEnumKey(raw);
    return switch (key) {
      'liquidglass' ||
      'ios27liquidglass' ||
      'ios27' ||
      'glass' ||
      'default' =>
        MiniAppThemePreset.liquidGlass,
      'minimalflat' || 'minimal' || 'flat' || 'swiss' =>
        MiniAppThemePreset.minimalFlat,
      'editorial' || 'paper' || 'warmpaper' || 'magazine' =>
        MiniAppThemePreset.editorial,
      'solidnative' || 'solid' || 'native' || 'grouped' =>
        MiniAppThemePreset.solidNative,
      'custom' || 'brand' => MiniAppThemePreset.custom,
      _ => null,
    };
  }

  /// Parses [raw] or falls back to [fallback] (defaults to [liquidGlass]).
  static MiniAppThemePreset tryParse(
    Object? raw, {
    MiniAppThemePreset fallback = MiniAppThemePreset.liquidGlass,
  }) =>
      parseOrNull(raw) ?? fallback;
}

/// Surface material treatment for Mini-App cards, panels, and floating chrome.
enum MiniAppSurfaceStyle {
  liquidGlass('液态玻璃'),
  frosted('轻磨砂'),
  solid('清晰实色'),
  outlined('极简描边');

  const MiniAppSurfaceStyle(this.label);

  final String label;

  static MiniAppSurfaceStyle? parseOrNull(Object? raw) {
    if (raw is MiniAppSurfaceStyle) return raw;
    if (raw is! String) return null;
    final key = _normalizeEnumKey(raw);
    return switch (key) {
      'liquidglass' || 'glass' || 'ios27liquidglass' =>
        MiniAppSurfaceStyle.liquidGlass,
      'frosted' || 'blur' || 'translucent' => MiniAppSurfaceStyle.frosted,
      'solid' || 'opaque' || 'filled' => MiniAppSurfaceStyle.solid,
      'outlined' || 'outline' || 'bordered' || 'flat' =>
        MiniAppSurfaceStyle.outlined,
      _ => null,
    };
  }

  static MiniAppSurfaceStyle tryParse(
    Object? raw, {
    MiniAppSurfaceStyle fallback = MiniAppSurfaceStyle.liquidGlass,
  }) =>
      parseOrNull(raw) ?? fallback;
}

/// Spacing density for Mini-App lists, cards, and sections.
enum MiniAppDensity {
  compact('紧凑'),
  regular('标准'),
  spacious('舒展');

  const MiniAppDensity(this.label);

  final String label;

  static MiniAppDensity? parseOrNull(Object? raw) {
    if (raw is MiniAppDensity) return raw;
    if (raw is! String) return null;
    final key = _normalizeEnumKey(raw);
    return switch (key) {
      'compact' || 'dense' || 'tight' => MiniAppDensity.compact,
      'regular' ||
      'comfortable' ||
      'normal' ||
      'medium' ||
      'default' =>
        MiniAppDensity.regular,
      'spacious' || 'relaxed' || 'loose' => MiniAppDensity.spacious,
      _ => null,
    };
  }

  static MiniAppDensity tryParse(
    Object? raw, {
    MiniAppDensity fallback = MiniAppDensity.regular,
  }) =>
      parseOrNull(raw) ?? fallback;
}

/// Preferred color scheme declared by a Mini-App or overridden by the user.
enum MiniAppColorSchemePreference {
  system('跟随系统'),
  light('浅色'),
  dark('深色');

  const MiniAppColorSchemePreference(this.label);

  final String label;

  static MiniAppColorSchemePreference? parseOrNull(Object? raw) {
    if (raw is MiniAppColorSchemePreference) return raw;
    if (raw is! String) return null;
    final key = _normalizeEnumKey(raw);
    return switch (key) {
      'system' || 'auto' || 'followsystem' || 'default' =>
        MiniAppColorSchemePreference.system,
      'light' => MiniAppColorSchemePreference.light,
      'dark' => MiniAppColorSchemePreference.dark,
      _ => null,
    };
  }

  static MiniAppColorSchemePreference tryParse(
    Object? raw, {
    MiniAppColorSchemePreference fallback = MiniAppColorSchemePreference.system,
  }) =>
      parseOrNull(raw) ?? fallback;
}

/// Typography family style for Mini-App text hierarchy.
enum MiniAppFontFamily {
  system('系统默认'),
  editorial('人文衬线'),
  mono('等宽代码'),
  rounded('柔和圆体');

  const MiniAppFontFamily(this.label);

  final String label;

  /// Platform font family hint (`null` uses default system UI sans-serif).
  String? get platformFontFamily => switch (this) {
        MiniAppFontFamily.system => null,
        MiniAppFontFamily.editorial => 'Georgia',
        MiniAppFontFamily.mono => 'monospace',
        MiniAppFontFamily.rounded => 'SF Pro Rounded',
      };

  static MiniAppFontFamily? parseOrNull(Object? raw) {
    if (raw is MiniAppFontFamily) return raw;
    if (raw is! String) return null;
    final key = _normalizeEnumKey(raw);
    return switch (key) {
      'system' || 'default' || 'sans' || 'sf' => MiniAppFontFamily.system,
      'editorial' || 'serif' || 'georgia' => MiniAppFontFamily.editorial,
      'mono' || 'monospace' || 'code' => MiniAppFontFamily.mono,
      'rounded' || 'round' => MiniAppFontFamily.rounded,
      _ => null,
    };
  }

  static MiniAppFontFamily tryParse(
    Object? raw, {
    MiniAppFontFamily fallback = MiniAppFontFamily.system,
  }) =>
      parseOrNull(raw) ?? fallback;
}

/// Canvas background rendering mode declared in [MiniAppBackgroundConfig].
enum MiniAppBackgroundType {
  ambientGradient,
  solid,
  linearGradient,
  image;

  static MiniAppBackgroundType? parseOrNull(Object? raw) {
    if (raw is MiniAppBackgroundType) return raw;
    if (raw is! String) return null;
    final key = _normalizeEnumKey(raw);
    return switch (key) {
      'ambientgradient' || 'ambient' || 'aurora' =>
        MiniAppBackgroundType.ambientGradient,
      'solid' || 'color' || 'flat' => MiniAppBackgroundType.solid,
      'lineargradient' || 'linear' || 'gradient' =>
        MiniAppBackgroundType.linearGradient,
      'image' || 'asset' => MiniAppBackgroundType.image,
      _ => null,
    };
  }

  static MiniAppBackgroundType tryParse(
    Object? raw, {
    MiniAppBackgroundType fallback = MiniAppBackgroundType.ambientGradient,
  }) =>
      parseOrNull(raw) ?? fallback;
}

/// Color parsing, formatting, and WCAG 2.1 contrast helpers for Mini-App themes.
abstract final class MiniAppThemeColorUtils {
  /// Default WCAG AA normal-text contrast threshold (4.5:1).
  static const double kWcagAaContrast = 4.5;

  /// Default WCAG AAA / High-Contrast threshold (7.0:1).
  static const double kWcagAaaContrast = 7.0;

  static const Color _defaultLightOnDark = Color(0xFFFFFFFF);
  static const Color _defaultDarkOnLight = Color(0xFF0A111A);

  /// Maps named GrassBag accent strings to [GrassBagAccent] when recognized.
  static GrassBagAccent? tryParseGrassBagAccent(String? raw) {
    if (raw == null) return null;
    final key = _normalizeEnumKey(raw);
    return switch (key) {
      'teal' || 'ocean' || 'cyan' => GrassBagAccent.teal,
      'mist' || 'blue' || 'indigo' || 'sky' => GrassBagAccent.mist,
      'moss' || 'emerald' || 'green' || 'mint' => GrassBagAccent.moss,
      'dusk' || 'purple' || 'violet' => GrassBagAccent.dusk,
      'amber' || 'orange' || 'gold' || 'yellow' => GrassBagAccent.amber,
      'graphite' || 'slate' || 'gray' || 'grey' || 'neutral' =>
        GrassBagAccent.graphite,
      _ => null,
    };
  }

  /// Parses a hex string (`#RGB`, `#RGBA`, `#RRGGBB`, `#RRGGBBAA`, `0xAARRGGBB`),
  /// CSS `rgb(...)`/`rgba(...)`, or named accent color into a [Color].
  ///
  /// Returns `null` for invalid or unsupported inputs instead of throwing.
  static Color? parseColor(Object? raw, {bool isDark = false}) {
    if (raw is Color) return raw;
    if (raw is! String) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed.length > 64) return null;

    // 1. Named accent colors (GrassBag OKLCH presets + common Scripting/iOS names).
    final named = _parseNamedColor(trimmed, isDark: isDark);
    if (named != null) return named;

    // 2. Hex notation: #RGB, #RGBA, #RRGGBB, #RRGGBBAA
    if (trimmed.startsWith('#')) {
      final hex = trimmed.substring(1);
      if (!RegExp(r'^[0-9a-fA-F]+$').hasMatch(hex)) return null;
      if (hex.length == 3) {
        final r = int.parse('${hex[0]}${hex[0]}', radix: 16);
        final g = int.parse('${hex[1]}${hex[1]}', radix: 16);
        final b = int.parse('${hex[2]}${hex[2]}', radix: 16);
        return Color.fromARGB(0xFF, r, g, b);
      }
      if (hex.length == 4) {
        final r = int.parse('${hex[0]}${hex[0]}', radix: 16);
        final g = int.parse('${hex[1]}${hex[1]}', radix: 16);
        final b = int.parse('${hex[2]}${hex[2]}', radix: 16);
        final a = int.parse('${hex[3]}${hex[3]}', radix: 16);
        return Color.fromARGB(a, r, g, b);
      }
      if (hex.length == 6) {
        final rgb = int.tryParse(hex, radix: 16);
        if (rgb == null) return null;
        return Color(0xFF000000 | rgb);
      }
      if (hex.length == 8) {
        // CSS 8-digit hex is #RRGGBBAA.
        final r = int.parse(hex.substring(0, 2), radix: 16);
        final g = int.parse(hex.substring(2, 4), radix: 16);
        final b = int.parse(hex.substring(4, 6), radix: 16);
        final a = int.parse(hex.substring(6, 8), radix: 16);
        return Color.fromARGB(a, r, g, b);
      }
      return null;
    }

    // 3. Dart 0xAARRGGBB hex literal.
    if (trimmed.startsWith('0x') || trimmed.startsWith('0X')) {
      final hex = trimmed.substring(2);
      if (hex.length == 8 && RegExp(r'^[0-9a-fA-F]{8}$').hasMatch(hex)) {
        final argb = int.tryParse(hex, radix: 16);
        if (argb != null) return Color(argb);
      }
      return null;
    }

    // 4. CSS rgb(r, g, b) / rgba(r, g, b, a)
    final rgbMatch = RegExp(
      r'^rgba?\(\s*([+-]?\d+(?:\.\d+)?)\s*,\s*([+-]?\d+(?:\.\d+)?)\s*,\s*([+-]?\d+(?:\.\d+)?)(?:\s*,\s*([+-]?\d+(?:\.\d+)?))?\s*\)$',
      caseSensitive: false,
    ).firstMatch(trimmed);
    if (rgbMatch != null) {
      final hasAlpha = rgbMatch.group(4) != null;
      final isRgba = trimmed.toLowerCase().startsWith('rgba(');
      if (isRgba != hasAlpha) return null;
      final r = double.tryParse(rgbMatch.group(1)!);
      final g = double.tryParse(rgbMatch.group(2)!);
      final b = double.tryParse(rgbMatch.group(3)!);
      if (r == null || g == null || b == null) return null;
      if (r.isNaN || g.isNaN || b.isNaN) return null;
      if (r < 0 || r > 255 || g < 0 || g > 255 || b < 0 || b > 255) {
        return null;
      }
      var alpha = 1.0;
      if (hasAlpha) {
        final parsedAlpha = double.tryParse(rgbMatch.group(4)!);
        if (parsedAlpha == null ||
            parsedAlpha.isNaN ||
            parsedAlpha < 0.0 ||
            parsedAlpha > 1.0) {
          return null;
        }
        alpha = parsedAlpha;
      }
      return Color.fromARGB(
        (alpha * 255).round().clamp(0, 255),
        r.round().clamp(0, 255),
        g.round().clamp(0, 255),
        b.round().clamp(0, 255),
      );
    }

    return null;
  }

  static Color? _parseNamedColor(String raw, {required bool isDark}) {
    final key = _normalizeEnumKey(raw);
    final gb = tryParseGrassBagAccent(key);
    if (gb != null) return gb.swatchFor(isDark);
    return switch (key) {
      'rose' || 'red' || 'crimson' =>
        isDark ? const Color(0xFFFF7A85) : const Color(0xFFC2384B),
      'pink' || 'magenta' =>
        isDark ? const Color(0xFFF48FB1) : const Color(0xFFB83268),
      'coral' || 'terracotta' =>
        isDark ? const Color(0xFFE08B67) : const Color(0xFFB85D3B),
      'white' => const Color(0xFFFFFFFF),
      'black' => const Color(0xFF000000),
      'transparent' => const Color(0x00000000),
      _ => null,
    };
  }

  /// Formats [color] as `#RRGGBB` when opaque or `rgba(r, g, b, a)` when translucent.
  static String toCssColor(Color color) {
    final a = (color.a * 255).round().clamp(0, 255);
    final r = (color.r * 255).round().clamp(0, 255);
    final g = (color.g * 255).round().clamp(0, 255);
    final b = (color.b * 255).round().clamp(0, 255);
    if (a >= 255) {
      final rr = r.toRadixString(16).padLeft(2, '0').toUpperCase();
      final gg = g.toRadixString(16).padLeft(2, '0').toUpperCase();
      final bb = b.toRadixString(16).padLeft(2, '0').toUpperCase();
      return '#$rr$gg$bb';
    }
    final alphaNum = double.parse((a / 255.0).toStringAsFixed(3));
    return 'rgba($r, $g, $b, $alphaNum)';
  }

  /// Computes the WCAG 2.1 contrast ratio between [foreground] and [background].
  ///
  /// When [foreground] has alpha < 1.0, it is alpha-blended onto [background]
  /// first so translucent text/borders are evaluated accurately.
  static double contrastRatio(Color foreground, Color background) {
    final bgOpaque = background.a < 1.0
        ? Color.alphaBlend(background, const Color(0xFFFFFFFF))
        : background;
    final fgBlended =
        foreground.a < 1.0 ? Color.alphaBlend(foreground, bgOpaque) : foreground;
    final l1 = fgBlended.computeLuminance();
    final l2 = bgOpaque.computeLuminance();
    final lighter = math.max(l1, l2);
    final darker = math.min(l1, l2);
    return (lighter + 0.05) / (darker + 0.05);
  }

  /// Selects a WCAG-compliant foreground color on top of [background].
  ///
  /// Compares [lightCandidate] and [darkCandidate] by contrast ratio and falls
  /// back to pure white/black if neither reaches [minRatio] (default 4.5:1),
  /// guaranteeing readability across arbitrary custom accent colors.
  static Color accessibleOnColor(
    Color background, {
    Color lightCandidate = _defaultLightOnDark,
    Color darkCandidate = _defaultDarkOnLight,
    double minRatio = kWcagAaContrast,
  }) {
    final lightRatio = contrastRatio(lightCandidate, background);
    final darkRatio = contrastRatio(darkCandidate, background);
    final bestCandidate =
        lightRatio >= darkRatio ? lightCandidate : darkCandidate;
    final bestRatio = math.max(lightRatio, darkRatio);
    if (bestRatio >= minRatio) {
      return bestCandidate;
    }
    final pureWhiteRatio = contrastRatio(const Color(0xFFFFFFFF), background);
    final pureBlackRatio = contrastRatio(const Color(0xFF000000), background);
    return pureWhiteRatio >= pureBlackRatio
        ? const Color(0xFFFFFFFF)
        : const Color(0xFF000000);
  }

  /// Adjusts [foreground] toward pure white or pure black (preserving hue as
  /// closely as possible) until it meets [minRatio] contrast against [background].
  static Color ensureContrast(
    Color foreground,
    Color background, {
    double minRatio = kWcagAaContrast,
  }) {
    if (contrastRatio(foreground, background) >= minRatio) {
      return foreground;
    }
    final opaqueFg = foreground.withValues(alpha: 1.0);
    if (contrastRatio(opaqueFg, background) >= minRatio) {
      return opaqueFg;
    }
    final whiteRatio = contrastRatio(const Color(0xFFFFFFFF), background);
    final blackRatio = contrastRatio(const Color(0xFF000000), background);
    final target = whiteRatio >= blackRatio
        ? const Color(0xFFFFFFFF)
        : const Color(0xFF000000);

    var low = 0.0;
    var high = 1.0;
    var best = target;
    for (var i = 0; i < 12; i++) {
      final mid = (low + high) / 2.0;
      final candidate = Color.lerp(opaqueFg, target, mid)!;
      if (contrastRatio(candidate, background) >= minRatio) {
        best = candidate;
        high = mid;
      } else {
        low = mid;
      }
    }
    return best;
  }
}

/// Optional per-brightness semantic palette overrides in [MiniAppThemeConfig].
@immutable
class MiniAppPaletteOverride {
  const MiniAppPaletteOverride({
    this.primary,
    this.onPrimary,
    this.surface,
    this.surfaceSecondary,
    this.background,
    this.text,
    this.textSecondary,
    this.textMuted,
    this.border,
    this.borderStrong,
    this.ok,
    this.warn,
    this.error,
  });

  final Color? primary;
  final Color? onPrimary;
  final Color? surface;
  final Color? surfaceSecondary;
  final Color? background;
  final Color? text;
  final Color? textSecondary;
  final Color? textMuted;
  final Color? border;
  final Color? borderStrong;
  final Color? ok;
  final Color? warn;
  final Color? error;

  bool get isEmpty =>
      primary == null &&
      onPrimary == null &&
      surface == null &&
      surfaceSecondary == null &&
      background == null &&
      text == null &&
      textSecondary == null &&
      textMuted == null &&
      border == null &&
      borderStrong == null &&
      ok == null &&
      warn == null &&
      error == null;

  static MiniAppPaletteOverride? tryParse(
    Object? raw, {
    bool isDark = false,
  }) {
    if (raw is MiniAppPaletteOverride) return raw.isEmpty ? null : raw;
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    Color? read(List<String> keys) {
      for (final k in keys) {
        final parsed =
            MiniAppThemeColorUtils.parseColor(map[k], isDark: isDark);
        if (parsed != null) return parsed;
      }
      return null;
    }

    final parsed = MiniAppPaletteOverride(
      primary: read(const ['primary', 'accent', 'accentColor']),
      onPrimary: read(const ['onPrimary', 'onAccent']),
      surface: read(const ['surface', 'card']),
      surfaceSecondary: read(const ['surfaceSecondary', 'surface2', 'fill']),
      background: read(const ['background', 'bg', 'canvas']),
      text: read(const ['text', 'foreground']),
      textSecondary: read(const ['textSecondary', 'text2', 'secondaryText']),
      textMuted: read(const ['textMuted', 'text3', 'mutedText']),
      border: read(const ['border', 'separator', 'sep']),
      borderStrong: read(const ['borderStrong', 'sepStrong']),
      ok: read(const ['ok', 'success']),
      warn: read(const ['warn', 'warning']),
      error: read(const ['error', 'err', 'danger']),
    );
    return parsed.isEmpty ? null : parsed;
  }

  MiniAppPaletteOverride merge(MiniAppPaletteOverride? other) {
    if (other == null || other.isEmpty) return this;
    return MiniAppPaletteOverride(
      primary: other.primary ?? primary,
      onPrimary: other.onPrimary ?? onPrimary,
      surface: other.surface ?? surface,
      surfaceSecondary: other.surfaceSecondary ?? surfaceSecondary,
      background: other.background ?? background,
      text: other.text ?? text,
      textSecondary: other.textSecondary ?? textSecondary,
      textMuted: other.textMuted ?? textMuted,
      border: other.border ?? border,
      borderStrong: other.borderStrong ?? borderStrong,
      ok: other.ok ?? ok,
      warn: other.warn ?? warn,
      error: other.error ?? error,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        if (primary != null)
          'primary': MiniAppThemeColorUtils.toCssColor(primary!),
        if (onPrimary != null)
          'onPrimary': MiniAppThemeColorUtils.toCssColor(onPrimary!),
        if (surface != null)
          'surface': MiniAppThemeColorUtils.toCssColor(surface!),
        if (surfaceSecondary != null)
          'surfaceSecondary':
              MiniAppThemeColorUtils.toCssColor(surfaceSecondary!),
        if (background != null)
          'background': MiniAppThemeColorUtils.toCssColor(background!),
        if (text != null) 'text': MiniAppThemeColorUtils.toCssColor(text!),
        if (textSecondary != null)
          'textSecondary': MiniAppThemeColorUtils.toCssColor(textSecondary!),
        if (textMuted != null)
          'textMuted': MiniAppThemeColorUtils.toCssColor(textMuted!),
        if (border != null)
          'border': MiniAppThemeColorUtils.toCssColor(border!),
        if (borderStrong != null)
          'borderStrong': MiniAppThemeColorUtils.toCssColor(borderStrong!),
        if (ok != null) 'ok': MiniAppThemeColorUtils.toCssColor(ok!),
        if (warn != null) 'warn': MiniAppThemeColorUtils.toCssColor(warn!),
        if (error != null) 'error': MiniAppThemeColorUtils.toCssColor(error!),
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MiniAppPaletteOverride &&
          primary == other.primary &&
          onPrimary == other.onPrimary &&
          surface == other.surface &&
          surfaceSecondary == other.surfaceSecondary &&
          background == other.background &&
          text == other.text &&
          textSecondary == other.textSecondary &&
          textMuted == other.textMuted &&
          border == other.border &&
          borderStrong == other.borderStrong &&
          ok == other.ok &&
          warn == other.warn &&
          error == other.error;

  @override
  int get hashCode => Object.hash(
        primary,
        onPrimary,
        surface,
        surfaceSecondary,
        background,
        text,
        textSecondary,
        textMuted,
        border,
        borderStrong,
        ok,
        warn,
        error,
      );
}

/// Optional per-brightness canvas colors for [MiniAppBackgroundConfig].
@immutable
class MiniAppBackgroundTone {
  const MiniAppBackgroundTone({
    this.top,
    this.bottom,
    this.glow,
    this.glowSecondary,
    this.solid,
  });

  final Color? top;
  final Color? bottom;
  final Color? glow;
  final Color? glowSecondary;
  final Color? solid;

  bool get isEmpty =>
      top == null &&
      bottom == null &&
      glow == null &&
      glowSecondary == null &&
      solid == null;

  static MiniAppBackgroundTone? tryParse(
    Object? raw, {
    bool isDark = false,
  }) {
    if (raw is MiniAppBackgroundTone) return raw.isEmpty ? null : raw;
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final tone = MiniAppBackgroundTone(
      top: MiniAppThemeColorUtils.parseColor(map['top'], isDark: isDark),
      bottom: MiniAppThemeColorUtils.parseColor(map['bottom'], isDark: isDark),
      glow: MiniAppThemeColorUtils.parseColor(
        map['glow'] ?? map['glowPrimary'],
        isDark: isDark,
      ),
      glowSecondary: MiniAppThemeColorUtils.parseColor(
        map['glowSecondary'],
        isDark: isDark,
      ),
      solid: MiniAppThemeColorUtils.parseColor(
        map['solid'] ?? map['color'],
        isDark: isDark,
      ),
    );
    return tone.isEmpty ? null : tone;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        if (top != null) 'top': MiniAppThemeColorUtils.toCssColor(top!),
        if (bottom != null)
          'bottom': MiniAppThemeColorUtils.toCssColor(bottom!),
        if (glow != null) 'glow': MiniAppThemeColorUtils.toCssColor(glow!),
        if (glowSecondary != null)
          'glowSecondary': MiniAppThemeColorUtils.toCssColor(glowSecondary!),
        if (solid != null) 'solid': MiniAppThemeColorUtils.toCssColor(solid!),
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MiniAppBackgroundTone &&
          top == other.top &&
          bottom == other.bottom &&
          glow == other.glow &&
          glowSecondary == other.glowSecondary &&
          solid == other.solid;

  @override
  int get hashCode => Object.hash(top, bottom, glow, glowSecondary, solid);
}

/// Declarative canvas background specification inside [MiniAppThemeConfig].
@immutable
class MiniAppBackgroundConfig {
  const MiniAppBackgroundConfig({
    this.type = MiniAppBackgroundType.ambientGradient,
    this.light,
    this.dark,
    this.imageAsset,
  });

  final MiniAppBackgroundType type;
  final MiniAppBackgroundTone? light;
  final MiniAppBackgroundTone? dark;

  /// Safe package-relative image asset path (external URLs & traversal rejected).
  final String? imageAsset;

  static String? sanitizeImageAsset(Object? raw) {
    if (raw is! String) return null;
    final s = raw.trim();
    if (s.isEmpty || s.length > 256) return null;
    if (s.contains('\u0000') || s.contains('\\') || s.contains('..')) {
      return null;
    }
    final lower = s.toLowerCase();
    if (lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        lower.startsWith('//') ||
        lower.startsWith('file://') ||
        lower.startsWith('javascript:') ||
        lower.startsWith('/')) {
      return null;
    }
    return s;
  }

  static MiniAppBackgroundConfig? tryParse(Object? raw) {
    if (raw is MiniAppBackgroundConfig) return raw;
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    final rawType = MiniAppBackgroundType.tryParse(map['type']);
    final safeImage = sanitizeImageAsset(map['imageAsset'] ?? map['image']);
    final effectiveType =
        (rawType == MiniAppBackgroundType.image && safeImage == null)
            ? MiniAppBackgroundType.ambientGradient
            : rawType;
    return MiniAppBackgroundConfig(
      type: effectiveType,
      light: MiniAppBackgroundTone.tryParse(map['light'], isDark: false),
      dark: MiniAppBackgroundTone.tryParse(map['dark'], isDark: true),
      imageAsset: safeImage,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'type': type.name,
        if (light != null && !light!.isEmpty) 'light': light!.toJson(),
        if (dark != null && !dark!.isEmpty) 'dark': dark!.toJson(),
        if (imageAsset != null && imageAsset!.isNotEmpty)
          'imageAsset': imageAsset,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MiniAppBackgroundConfig &&
          type == other.type &&
          light == other.light &&
          dark == other.dark &&
          imageAsset == other.imageAsset;

  @override
  int get hashCode => Object.hash(type, light, dark, imageAsset);
}

/// Declarative Mini-App theme configuration stored in `script.json` or
/// `GbMiniAppPackage.theme` (Layer 2) and optional runtime overrides (Layer 3).
@immutable
class MiniAppThemeConfig {
  const MiniAppThemeConfig({
    this.preset = MiniAppThemePreset.liquidGlass,
    this.surfaceStyle,
    this.colorScheme = MiniAppColorSchemePreference.system,
    this.accentColor,
    this.glassBlur,
    this.glassOpacity,
    this.radiusScale,
    this.typographyScale,
    this.density = MiniAppDensity.regular,
    this.fontFamily,
    this.allowUserOverride = true,
    this.lightPalette,
    this.darkPalette,
    this.background,
  });

  /// Safe parameter clamp bounds (enforced on both deserialization & resolution).
  static const double kMinGlassBlur = 0.0;
  static const double kMaxGlassBlur = 32.0;
  static const double kMinGlassOpacity = 0.35;
  static const double kMaxGlassOpacity = 1.0;
  static const double kMinRadiusScale = 0.4;
  static const double kMaxRadiusScale = 1.8;
  static const double kMinTypographyScale = 0.85;
  static const double kMaxTypographyScale = 1.35;

  /// Out-of-the-box default configuration: modern Apple iOS 27 translucent liquid glass.
  static const MiniAppThemeConfig liquidGlassDefault = MiniAppThemeConfig();

  final MiniAppThemePreset preset;
  final MiniAppSurfaceStyle? surfaceStyle;
  final MiniAppColorSchemePreference colorScheme;

  /// Accent color name (`'teal'`, `'mist'`, `'moss'`, `'dusk'`, `'amber'`,
  /// `'graphite'`, `'indigo'`, etc.) or hex/rgb CSS color string.
  final String? accentColor;

  /// Floating chrome backdrop blur sigma, safely clamped to `[0.0, 32.0]`.
  final double? glassBlur;

  /// Translucent card opacity, safely clamped to `[0.35, 1.0]`.
  final double? glassOpacity;

  /// Multiplier applied to base corner radii, safely clamped to `[0.4, 1.8]`.
  final double? radiusScale;

  /// Multiplier applied to typography scale, safely clamped to `[0.85, 1.35]`.
  final double? typographyScale;

  final MiniAppDensity density;
  final MiniAppFontFamily? fontFamily;
  final bool allowUserOverride;
  final MiniAppPaletteOverride? lightPalette;
  final MiniAppPaletteOverride? darkPalette;
  final MiniAppBackgroundConfig? background;

  /// Clamps a numeric blur value safely into `[0.0, 32.0]`.
  static double clampGlassBlur(double value) =>
      _clampFinite(value, kMinGlassBlur, kMaxGlassBlur, fallback: 20.0);

  /// Clamps a numeric glass opacity safely into `[0.35, 1.0]`.
  static double clampGlassOpacity(double value) =>
      _clampFinite(value, kMinGlassOpacity, kMaxGlassOpacity, fallback: 0.78);

  /// Clamps a numeric radius scale safely into `[0.4, 1.8]`.
  static double clampRadiusScale(double value) =>
      _clampFinite(value, kMinRadiusScale, kMaxRadiusScale, fallback: 1.0);

  /// Clamps a numeric typography scale safely into `[0.85, 1.35]`.
  static double clampTypographyScale(double value) => _clampFinite(
        value,
        kMinTypographyScale,
        kMaxTypographyScale,
        fallback: 1.0,
      );

  /// Parses [raw] into a sanitized [MiniAppThemeConfig], returning `null` if
  /// [raw] is neither a [MiniAppThemeConfig] nor a JSON `Map`.
  static MiniAppThemeConfig? tryParse(
    Object? raw, {
    String? fallbackAccent,
  }) {
    if (raw is MiniAppThemeConfig) {
      return raw.sanitized().withFallbackAccent(fallbackAccent);
    }
    if (raw is! Map) return null;
    return MiniAppThemeConfig.fromJson(
      Map<String, dynamic>.from(raw),
      fallbackAccent: fallbackAccent,
    );
  }

  /// Parses a JSON map (supporting both flat `lightPalette`/`darkPalette` and
  /// nested `palette: { light, dark }` formats) with automatic range clamping.
  factory MiniAppThemeConfig.fromJson(
    Map<String, dynamic> json, {
    String? fallbackAccent,
  }) {
    final rawAccent = _readCleanAccent(
      json['accentColor'] ?? json['accent'],
      fallback: fallbackAccent,
    );
    final rawPalette = json['palette'];
    final paletteMap =
        rawPalette is Map ? Map<String, dynamic>.from(rawPalette) : null;

    final lightPal = MiniAppPaletteOverride.tryParse(
      json['lightPalette'] ?? paletteMap?['light'],
      isDark: false,
    );
    final darkPal = MiniAppPaletteOverride.tryParse(
      json['darkPalette'] ?? paletteMap?['dark'],
      isDark: true,
    );

    final rawBlur = _tryParseFiniteDouble(json['glassBlur']);
    final rawOpacity = _tryParseFiniteDouble(json['glassOpacity']);
    final rawRadius = _tryParseFiniteDouble(json['radiusScale']);
    final rawTypeScale = _tryParseFiniteDouble(json['typographyScale']);

    return MiniAppThemeConfig(
      preset: MiniAppThemePreset.tryParse(json['preset']),
      surfaceStyle: MiniAppSurfaceStyle.parseOrNull(json['surfaceStyle']),
      colorScheme: MiniAppColorSchemePreference.tryParse(
        json['colorScheme'] ?? json['preferredColorScheme'],
      ),
      accentColor: rawAccent,
      glassBlur: rawBlur != null ? clampGlassBlur(rawBlur) : null,
      glassOpacity: rawOpacity != null ? clampGlassOpacity(rawOpacity) : null,
      radiusScale: rawRadius != null ? clampRadiusScale(rawRadius) : null,
      typographyScale:
          rawTypeScale != null ? clampTypographyScale(rawTypeScale) : null,
      density: MiniAppDensity.tryParse(json['density']),
      fontFamily: MiniAppFontFamily.parseOrNull(json['fontFamily']),
      allowUserOverride: json['allowUserOverride'] is bool
          ? json['allowUserOverride'] as bool
          : true,
      lightPalette: lightPal,
      darkPalette: darkPal,
      background: MiniAppBackgroundConfig.tryParse(json['background']),
    );
  }

  /// Returns a copy with all numeric bounds strictly clamped and unsafe image
  /// background paths stripped.
  MiniAppThemeConfig sanitized() {
    final safeBg = background == null
        ? null
        : MiniAppBackgroundConfig(
            type: (background!.type == MiniAppBackgroundType.image &&
                    MiniAppBackgroundConfig.sanitizeImageAsset(
                          background!.imageAsset,
                        ) ==
                        null)
                ? MiniAppBackgroundType.ambientGradient
                : background!.type,
            light: background!.light,
            dark: background!.dark,
            imageAsset: MiniAppBackgroundConfig.sanitizeImageAsset(
              background!.imageAsset,
            ),
          );
    return MiniAppThemeConfig(
      preset: preset,
      surfaceStyle: surfaceStyle,
      colorScheme: colorScheme,
      accentColor: _readCleanAccent(accentColor),
      glassBlur: glassBlur != null ? clampGlassBlur(glassBlur!) : null,
      glassOpacity:
          glassOpacity != null ? clampGlassOpacity(glassOpacity!) : null,
      radiusScale: radiusScale != null ? clampRadiusScale(radiusScale!) : null,
      typographyScale: typographyScale != null
          ? clampTypographyScale(typographyScale!)
          : null,
      density: density,
      fontFamily: fontFamily,
      allowUserOverride: allowUserOverride,
      lightPalette:
          (lightPalette != null && !lightPalette!.isEmpty) ? lightPalette : null,
      darkPalette:
          (darkPalette != null && !darkPalette!.isEmpty) ? darkPalette : null,
      background: safeBg,
    );
  }

  /// Returns this config with [fallbackAccent] filled in if [accentColor] is
  /// absent or blank (preserving legacy `GbMiniAppPackage.accent`).
  MiniAppThemeConfig withFallbackAccent(String? fallbackAccent) {
    if (accentColor != null && accentColor!.trim().isNotEmpty) return this;
    final cleaned = _readCleanAccent(fallbackAccent);
    if (cleaned == null) return this;
    return copyWith(accentColor: cleaned);
  }

  /// Merges an overlay config (e.g. from runtime `<ThemeProvider>`) on top of
  /// this base config.
  MiniAppThemeConfig merge(MiniAppThemeConfig? overlay) {
    if (overlay == null) return this;
    final cleanOverlay = overlay.sanitized();
    return MiniAppThemeConfig(
      preset: cleanOverlay.preset,
      surfaceStyle: cleanOverlay.surfaceStyle ?? surfaceStyle,
      colorScheme: cleanOverlay.colorScheme != MiniAppColorSchemePreference.system
          ? cleanOverlay.colorScheme
          : colorScheme,
      accentColor: cleanOverlay.accentColor ?? accentColor,
      glassBlur: cleanOverlay.glassBlur ?? glassBlur,
      glassOpacity: cleanOverlay.glassOpacity ?? glassOpacity,
      radiusScale: cleanOverlay.radiusScale ?? radiusScale,
      typographyScale: cleanOverlay.typographyScale ?? typographyScale,
      density: cleanOverlay.density != MiniAppDensity.regular
          ? cleanOverlay.density
          : density,
      fontFamily: cleanOverlay.fontFamily ?? fontFamily,
      allowUserOverride: allowUserOverride && cleanOverlay.allowUserOverride,
      lightPalette: lightPalette != null
          ? lightPalette!.merge(cleanOverlay.lightPalette)
          : cleanOverlay.lightPalette,
      darkPalette: darkPalette != null
          ? darkPalette!.merge(cleanOverlay.darkPalette)
          : cleanOverlay.darkPalette,
      background: cleanOverlay.background ?? background,
    );
  }

  MiniAppThemeConfig copyWith({
    MiniAppThemePreset? preset,
    MiniAppSurfaceStyle? surfaceStyle,
    bool clearSurfaceStyle = false,
    MiniAppColorSchemePreference? colorScheme,
    String? accentColor,
    bool clearAccentColor = false,
    double? glassBlur,
    bool clearGlassBlur = false,
    double? glassOpacity,
    bool clearGlassOpacity = false,
    double? radiusScale,
    bool clearRadiusScale = false,
    double? typographyScale,
    bool clearTypographyScale = false,
    MiniAppDensity? density,
    MiniAppFontFamily? fontFamily,
    bool clearFontFamily = false,
    bool? allowUserOverride,
    MiniAppPaletteOverride? lightPalette,
    bool clearLightPalette = false,
    MiniAppPaletteOverride? darkPalette,
    bool clearDarkPalette = false,
    MiniAppBackgroundConfig? background,
    bool clearBackground = false,
  }) {
    return MiniAppThemeConfig(
      preset: preset ?? this.preset,
      surfaceStyle:
          clearSurfaceStyle ? null : (surfaceStyle ?? this.surfaceStyle),
      colorScheme: colorScheme ?? this.colorScheme,
      accentColor: clearAccentColor ? null : (accentColor ?? this.accentColor),
      glassBlur: clearGlassBlur ? null : (glassBlur ?? this.glassBlur),
      glassOpacity:
          clearGlassOpacity ? null : (glassOpacity ?? this.glassOpacity),
      radiusScale: clearRadiusScale ? null : (radiusScale ?? this.radiusScale),
      typographyScale: clearTypographyScale
          ? null
          : (typographyScale ?? this.typographyScale),
      density: density ?? this.density,
      fontFamily: clearFontFamily ? null : (fontFamily ?? this.fontFamily),
      allowUserOverride: allowUserOverride ?? this.allowUserOverride,
      lightPalette:
          clearLightPalette ? null : (lightPalette ?? this.lightPalette),
      darkPalette: clearDarkPalette ? null : (darkPalette ?? this.darkPalette),
      background: clearBackground ? null : (background ?? this.background),
    );
  }

  Map<String, dynamic> toJson() {
    final safe = sanitized();
    return <String, dynamic>{
      'preset': safe.preset.name,
      if (safe.surfaceStyle != null) 'surfaceStyle': safe.surfaceStyle!.name,
      'colorScheme': safe.colorScheme.name,
      if (safe.accentColor != null) 'accentColor': safe.accentColor,
      if (safe.glassBlur != null) 'glassBlur': safe.glassBlur,
      if (safe.glassOpacity != null) 'glassOpacity': safe.glassOpacity,
      if (safe.radiusScale != null) 'radiusScale': safe.radiusScale,
      if (safe.typographyScale != null) 'typographyScale': safe.typographyScale,
      'density': safe.density.name,
      if (safe.fontFamily != null) 'fontFamily': safe.fontFamily!.name,
      'allowUserOverride': safe.allowUserOverride,
      if (safe.lightPalette != null && !safe.lightPalette!.isEmpty)
        'lightPalette': safe.lightPalette!.toJson(),
      if (safe.darkPalette != null && !safe.darkPalette!.isEmpty)
        'darkPalette': safe.darkPalette!.toJson(),
      if (safe.background != null) 'background': safe.background!.toJson(),
    };
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MiniAppThemeConfig &&
          preset == other.preset &&
          surfaceStyle == other.surfaceStyle &&
          colorScheme == other.colorScheme &&
          accentColor == other.accentColor &&
          glassBlur == other.glassBlur &&
          glassOpacity == other.glassOpacity &&
          radiusScale == other.radiusScale &&
          typographyScale == other.typographyScale &&
          density == other.density &&
          fontFamily == other.fontFamily &&
          allowUserOverride == other.allowUserOverride &&
          lightPalette == other.lightPalette &&
          darkPalette == other.darkPalette &&
          background == other.background;

  @override
  int get hashCode => Object.hash(
        preset,
        surfaceStyle,
        colorScheme,
        accentColor,
        glassBlur,
        glassOpacity,
        radiusScale,
        typographyScale,
        density,
        fontFamily,
        allowUserOverride,
        lightPalette,
        darkPalette,
        background,
      );
}

/// Per-Mini-App end-user appearance preferences (Layer 4).
///
/// Stylistic fields ([colorScheme], [preset], [accentColor], [surfaceStyle],
/// [density]) are only applied when `config.allowUserOverride == true`.
/// Accessibility/power-saving [forceReduceTransparency] is always honored.
@immutable
class MiniAppUserThemeOverride {
  const MiniAppUserThemeOverride({
    this.colorScheme,
    this.preset,
    this.accentColor,
    this.surfaceStyle,
    this.density,
    this.forceReduceTransparency = false,
  });

  static const MiniAppUserThemeOverride none = MiniAppUserThemeOverride();

  final MiniAppColorSchemePreference? colorScheme;
  final MiniAppThemePreset? preset;
  final String? accentColor;
  final MiniAppSurfaceStyle? surfaceStyle;
  final MiniAppDensity? density;

  /// Explicit user accessibility / power-saving preference to disable translucent
  /// glass surfaces even if a Mini-App sets `allowUserOverride: false`.
  final bool forceReduceTransparency;

  bool get isEmpty =>
      colorScheme == null &&
      preset == null &&
      (accentColor == null || accentColor!.trim().isEmpty) &&
      surfaceStyle == null &&
      density == null &&
      !forceReduceTransparency;

  static MiniAppUserThemeOverride? tryParse(Object? raw) {
    if (raw is MiniAppUserThemeOverride) return raw;
    if (raw is! Map) return null;
    final map = Map<String, dynamic>.from(raw);
    return MiniAppUserThemeOverride(
      colorScheme: MiniAppColorSchemePreference.parseOrNull(map['colorScheme']),
      preset: MiniAppThemePreset.parseOrNull(map['preset']),
      accentColor: _readCleanAccent(map['accentColor'] ?? map['accent']),
      surfaceStyle: MiniAppSurfaceStyle.parseOrNull(map['surfaceStyle']),
      density: MiniAppDensity.parseOrNull(map['density']),
      forceReduceTransparency: map['forceReduceTransparency'] == true,
    );
  }

  MiniAppUserThemeOverride copyWith({
    MiniAppColorSchemePreference? colorScheme,
    bool clearColorScheme = false,
    MiniAppThemePreset? preset,
    bool clearPreset = false,
    String? accentColor,
    bool clearAccentColor = false,
    MiniAppSurfaceStyle? surfaceStyle,
    bool clearSurfaceStyle = false,
    MiniAppDensity? density,
    bool clearDensity = false,
    bool? forceReduceTransparency,
  }) {
    return MiniAppUserThemeOverride(
      colorScheme: clearColorScheme ? null : (colorScheme ?? this.colorScheme),
      preset: clearPreset ? null : (preset ?? this.preset),
      accentColor: clearAccentColor ? null : (accentColor ?? this.accentColor),
      surfaceStyle:
          clearSurfaceStyle ? null : (surfaceStyle ?? this.surfaceStyle),
      density: clearDensity ? null : (density ?? this.density),
      forceReduceTransparency:
          forceReduceTransparency ?? this.forceReduceTransparency,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        if (colorScheme != null) 'colorScheme': colorScheme!.name,
        if (preset != null) 'preset': preset!.name,
        if (accentColor != null && accentColor!.trim().isNotEmpty)
          'accentColor': accentColor!.trim(),
        if (surfaceStyle != null) 'surfaceStyle': surfaceStyle!.name,
        if (density != null) 'density': density!.name,
        if (forceReduceTransparency) 'forceReduceTransparency': true,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MiniAppUserThemeOverride &&
          colorScheme == other.colorScheme &&
          preset == other.preset &&
          accentColor == other.accentColor &&
          surfaceStyle == other.surfaceStyle &&
          density == other.density &&
          forceReduceTransparency == other.forceReduceTransparency;

  @override
  int get hashCode => Object.hash(
        colorScheme,
        preset,
        accentColor,
        surfaceStyle,
        density,
        forceReduceTransparency,
      );
}

/// Resolved semantic color tokens for a Mini-App runtime instance.
@immutable
class MiniAppThemeColors {
  const MiniAppThemeColors({
    required this.primary,
    required this.primaryHi,
    required this.onPrimary,
    required this.primarySoft,
    required this.background,
    required this.backgroundTop,
    required this.backgroundBottom,
    required this.backgroundGrouped,
    required this.glowPrimary,
    required this.glowSecondary,
    required this.surface,
    required this.surfaceSolid,
    required this.surfaceSecondary,
    required this.floatingSurface,
    required this.border,
    required this.borderStrong,
    required this.text,
    required this.textSecondary,
    required this.textMuted,
    required this.ok,
    required this.okSoft,
    required this.warn,
    required this.warnSoft,
    required this.error,
    required this.errorSoft,
    required this.badgeBackground,
    required this.badgeBorder,
    required this.badgeForeground,
  });

  final Color primary;
  final Color primaryHi;
  final Color onPrimary;
  final Color primarySoft;
  final Color background;
  final Color backgroundTop;
  final Color backgroundBottom;
  final Color backgroundGrouped;
  final Color glowPrimary;
  final Color glowSecondary;
  final Color surface;
  final Color surfaceSolid;
  final Color surfaceSecondary;
  final Color floatingSurface;
  final Color border;
  final Color borderStrong;
  final Color text;
  final Color textSecondary;
  final Color textMuted;
  final Color ok;
  final Color okSoft;
  final Color warn;
  final Color warnSoft;
  final Color error;
  final Color errorSoft;
  final Color badgeBackground;
  final Color badgeBorder;
  final Color badgeForeground;

  /// Pure JSON-safe map exposed under `theme.colors` in TSX `useTheme()`.
  Map<String, dynamic> toScriptMap() => <String, dynamic>{
        'primary': MiniAppThemeColorUtils.toCssColor(primary),
        'primaryHi': MiniAppThemeColorUtils.toCssColor(primaryHi),
        'onPrimary': MiniAppThemeColorUtils.toCssColor(onPrimary),
        'primarySoft': MiniAppThemeColorUtils.toCssColor(primarySoft),
        'background': MiniAppThemeColorUtils.toCssColor(background),
        'backgroundTop': MiniAppThemeColorUtils.toCssColor(backgroundTop),
        'backgroundBottom': MiniAppThemeColorUtils.toCssColor(backgroundBottom),
        'backgroundGrouped':
            MiniAppThemeColorUtils.toCssColor(backgroundGrouped),
        'surface': MiniAppThemeColorUtils.toCssColor(surface),
        'surfaceSolid': MiniAppThemeColorUtils.toCssColor(surfaceSolid),
        'surfaceSecondary': MiniAppThemeColorUtils.toCssColor(surfaceSecondary),
        'floatingSurface': MiniAppThemeColorUtils.toCssColor(floatingSurface),
        'border': MiniAppThemeColorUtils.toCssColor(border),
        'borderStrong': MiniAppThemeColorUtils.toCssColor(borderStrong),
        'text': MiniAppThemeColorUtils.toCssColor(text),
        'textSecondary': MiniAppThemeColorUtils.toCssColor(textSecondary),
        'textMuted': MiniAppThemeColorUtils.toCssColor(textMuted),
        'ok': MiniAppThemeColorUtils.toCssColor(ok),
        'okSoft': MiniAppThemeColorUtils.toCssColor(okSoft),
        'warn': MiniAppThemeColorUtils.toCssColor(warn),
        'warnSoft': MiniAppThemeColorUtils.toCssColor(warnSoft),
        'error': MiniAppThemeColorUtils.toCssColor(error),
        'errorSoft': MiniAppThemeColorUtils.toCssColor(errorSoft),
        'badgeBackground': MiniAppThemeColorUtils.toCssColor(badgeBackground),
        'badgeBorder': MiniAppThemeColorUtils.toCssColor(badgeBorder),
        'badgeForeground': MiniAppThemeColorUtils.toCssColor(badgeForeground),
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MiniAppThemeColors &&
          primary == other.primary &&
          primaryHi == other.primaryHi &&
          onPrimary == other.onPrimary &&
          primarySoft == other.primarySoft &&
          background == other.background &&
          backgroundTop == other.backgroundTop &&
          backgroundBottom == other.backgroundBottom &&
          backgroundGrouped == other.backgroundGrouped &&
          glowPrimary == other.glowPrimary &&
          glowSecondary == other.glowSecondary &&
          surface == other.surface &&
          surfaceSolid == other.surfaceSolid &&
          surfaceSecondary == other.surfaceSecondary &&
          floatingSurface == other.floatingSurface &&
          border == other.border &&
          borderStrong == other.borderStrong &&
          text == other.text &&
          textSecondary == other.textSecondary &&
          textMuted == other.textMuted &&
          ok == other.ok &&
          okSoft == other.okSoft &&
          warn == other.warn &&
          warnSoft == other.warnSoft &&
          error == other.error &&
          errorSoft == other.errorSoft &&
          badgeBackground == other.badgeBackground &&
          badgeBorder == other.badgeBorder &&
          badgeForeground == other.badgeForeground;

  @override
  int get hashCode => Object.hashAll([
        primary,
        primaryHi,
        onPrimary,
        primarySoft,
        background,
        backgroundTop,
        backgroundBottom,
        backgroundGrouped,
        glowPrimary,
        glowSecondary,
        surface,
        surfaceSolid,
        surfaceSecondary,
        floatingSurface,
        border,
        borderStrong,
        text,
        textSecondary,
        textMuted,
        ok,
        okSoft,
        warn,
        warnSoft,
        error,
        errorSoft,
        badgeBackground,
        badgeBorder,
        badgeForeground,
      ]);
}

/// Resolved corner radius ladder scaled by `radiusScale`.
@immutable
class MiniAppThemeRadii {
  const MiniAppThemeRadii({
    required this.sm,
    required this.control,
    required this.badge,
    required this.md,
    required this.lg,
    required this.xl,
    this.pill = 999.0,
  });

  factory MiniAppThemeRadii.scaled(double scale) {
    final s = MiniAppThemeConfig.clampRadiusScale(scale);
    return MiniAppThemeRadii(
      sm: _round1(8.0 * s),
      control: _round1(12.0 * s),
      badge: _round1(11.5 * s),
      md: _round1(14.0 * s),
      lg: _round1(20.0 * s),
      xl: _round1(24.0 * s),
      pill: 999.0,
    );
  }

  final double sm;
  final double control;
  final double badge;
  final double md;
  final double lg;
  final double xl;
  final double pill;

  Map<String, dynamic> toScriptMap() => <String, dynamic>{
        'sm': sm,
        'control': control,
        'badge': badge,
        'md': md,
        'lg': lg,
        'xl': xl,
        'pill': pill,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MiniAppThemeRadii &&
          sm == other.sm &&
          control == other.control &&
          badge == other.badge &&
          md == other.md &&
          lg == other.lg &&
          xl == other.xl &&
          pill == other.pill;

  @override
  int get hashCode => Object.hash(sm, control, badge, md, lg, xl, pill);
}

/// Resolved spacing scale driven by [MiniAppDensity].
@immutable
class MiniAppThemeSpacing {
  const MiniAppThemeSpacing({
    required this.xs,
    required this.sm,
    required this.md,
    required this.lg,
    required this.xl,
    required this.listRowVertical,
    required this.sectionGap,
    required this.cardPadding,
  });

  factory MiniAppThemeSpacing.forDensity(MiniAppDensity density) =>
      switch (density) {
        MiniAppDensity.compact => const MiniAppThemeSpacing(
            xs: 4.0,
            sm: 6.0,
            md: 10.0,
            lg: 14.0,
            xl: 20.0,
            listRowVertical: 7.0,
            sectionGap: 8.0,
            cardPadding: 12.0,
          ),
        MiniAppDensity.regular => const MiniAppThemeSpacing(
            xs: 4.0,
            sm: 8.0,
            md: 12.0,
            lg: 16.0,
            xl: 24.0,
            listRowVertical: 10.0,
            sectionGap: 12.0,
            cardPadding: 16.0,
          ),
        MiniAppDensity.spacious => const MiniAppThemeSpacing(
            xs: 6.0,
            sm: 10.0,
            md: 16.0,
            lg: 22.0,
            xl: 30.0,
            listRowVertical: 13.0,
            sectionGap: 16.0,
            cardPadding: 20.0,
          ),
      };

  final double xs;
  final double sm;
  final double md;
  final double lg;
  final double xl;
  final double listRowVertical;
  final double sectionGap;
  final double cardPadding;

  Map<String, dynamic> toScriptMap() => <String, dynamic>{
        'xs': xs,
        'sm': sm,
        'md': md,
        'lg': lg,
        'xl': xl,
        'listRowVertical': listRowVertical,
        'sectionGap': sectionGap,
        'cardPadding': cardPadding,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MiniAppThemeSpacing &&
          xs == other.xs &&
          sm == other.sm &&
          md == other.md &&
          lg == other.lg &&
          xl == other.xl &&
          listRowVertical == other.listRowVertical &&
          sectionGap == other.sectionGap &&
          cardPadding == other.cardPadding;

  @override
  int get hashCode => Object.hash(
        xs,
        sm,
        md,
        lg,
        xl,
        listRowVertical,
        sectionGap,
        cardPadding,
      );
}

/// Resolved typography tokens for a Mini-App runtime instance.
@immutable
class MiniAppThemeTypography {
  const MiniAppThemeTypography({
    required this.fontFamily,
    required this.fontFamilyName,
    required this.scale,
    required this.bodyLineHeight,
  });

  final MiniAppFontFamily fontFamily;
  final String? fontFamilyName;
  final double scale;
  final double bodyLineHeight;

  Map<String, dynamic> toScriptMap() => <String, dynamic>{
        'fontFamily': fontFamily.name,
        if (fontFamilyName != null) 'fontFamilyName': fontFamilyName,
        'scale': scale,
        'bodyLineHeight': bodyLineHeight,
      };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MiniAppThemeTypography &&
          fontFamily == other.fontFamily &&
          fontFamilyName == other.fontFamilyName &&
          scale == other.scale &&
          bodyLineHeight == other.bodyLineHeight;

  @override
  int get hashCode =>
      Object.hash(fontFamily, fontFamilyName, scale, bodyLineHeight);
}

/// Resolved surface rendering recipe (after accessibility/tier guardrails).
@immutable
class MiniAppSurfaceRecipe {
  const MiniAppSurfaceRecipe({
    required this.requestedStyle,
    required this.effectiveStyle,
    required this.glassBlur,
    required this.glassOpacity,
    required this.borderWidth,
    required this.paintTopSheen,
    required this.useHeavyShadow,
    required this.useBackdropBlur,
    required this.backgroundType,
    this.backgroundImageAsset,
  });

  final MiniAppSurfaceStyle requestedStyle;
  final MiniAppSurfaceStyle effectiveStyle;
  final double glassBlur;
  final double glassOpacity;
  final double borderWidth;

  /// Explicitly `false` under modern iOS 27 restrained glass rules (no top glare arc).
  final bool paintTopSheen;

  /// Explicitly `false` under modern iOS 27 restrained glass rules (no muddy drop shadow).
  final bool useHeavyShadow;

  /// `true` only when floating chrome can legally apply real BackdropFilter blur.
  final bool useBackdropBlur;

  final MiniAppBackgroundType backgroundType;
  final String? backgroundImageAsset;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MiniAppSurfaceRecipe &&
          requestedStyle == other.requestedStyle &&
          effectiveStyle == other.effectiveStyle &&
          glassBlur == other.glassBlur &&
          glassOpacity == other.glassOpacity &&
          borderWidth == other.borderWidth &&
          paintTopSheen == other.paintTopSheen &&
          useHeavyShadow == other.useHeavyShadow &&
          useBackdropBlur == other.useBackdropBlur &&
          backgroundType == other.backgroundType &&
          backgroundImageAsset == other.backgroundImageAsset;

  @override
  int get hashCode => Object.hash(
        requestedStyle,
        effectiveStyle,
        glassBlur,
        glassOpacity,
        borderWidth,
        paintTopSheen,
        useHeavyShadow,
        useBackdropBlur,
        backgroundType,
        backgroundImageAsset,
      );
}

/// Fully resolved, immutable runtime theme consumed by Flutter renderers,
/// Apple SwiftUI Surface adapters, and TSX `useTheme()`.
@immutable
class MiniAppThemeData {
  const MiniAppThemeData({
    required this.preset,
    required this.brightness,
    required this.surfaceStyle,
    required this.requestedSurfaceStyle,
    required this.density,
    required this.fontFamily,
    required this.highContrast,
    required this.reduceTransparency,
    required this.reduceMotion,
    required this.glassTier,
    GrassBagGlassTier? floatingGlassTier,
    required this.allowUserOverride,
    required this.radiusScale,
    required this.typographyScale,
    required this.colors,
    required this.radii,
    required this.spacing,
    required this.typography,
    required this.surface,
  }) : floatingGlassTier = floatingGlassTier ?? glassTier;

  final MiniAppThemePreset preset;
  final Brightness brightness;

  /// Effective surface style after mandatory accessibility/performance guardrails.
  final MiniAppSurfaceStyle surfaceStyle;

  /// Surface style requested by preset/config/user prior to guardrails.
  final MiniAppSurfaceStyle requestedSurfaceStyle;

  final MiniAppDensity density;
  final MiniAppFontFamily fontFamily;
  final bool highContrast;
  final bool reduceTransparency;
  final bool reduceMotion;
  final GrassBagGlassTier glassTier;

  /// Real optical glass tier for Layer-2 floating chrome (Dock TabBar, top
  /// navigation capsules, FloatingActionBar, sheets, toasts, and glass controls).
  ///
  /// Preserves real hardware Liquid Glass across `editorial`, `minimalFlat`, and
  /// `solidNative` content presets while still honoring mandatory accessibility
  /// and thermal solid-tier guardrails (`highContrast`, `reduceTransparency`,
  /// `hostGlassTier == solid`).
  final GrassBagGlassTier floatingGlassTier;
  final bool allowUserOverride;
  final double radiusScale;
  final double typographyScale;
  final MiniAppThemeColors colors;
  final MiniAppThemeRadii radii;
  final MiniAppThemeSpacing spacing;
  final MiniAppThemeTypography typography;
  final MiniAppSurfaceRecipe surface;

  bool get isDark => brightness == Brightness.dark;
  double get glassBlur => surface.glassBlur;
  double get glassOpacity => surface.glassOpacity;

  /// Serializes this resolved theme into a pure JSON-safe Map for TSX `useTheme()`.
  Map<String, dynamic> toScriptMap() => <String, dynamic>{
        'preset': preset.name,
        'colorScheme': isDark ? 'dark' : 'light',
        'isDark': isDark,
        'surfaceStyle': surfaceStyle.name,
        'density': density.name,
        'fontFamily': fontFamily.name,
        'glassBlur': surface.glassBlur,
        'glassOpacity': surface.glassOpacity,
        'radiusScale': radiusScale,
        'typographyScale': typographyScale,
        'reduceMotion': reduceMotion,
        'reduceTransparency': reduceTransparency,
        'highContrast': highContrast,
        'glassTier': glassTier.name,
        'floatingGlassTier': floatingGlassTier.name,
        'allowUserOverride': allowUserOverride,
        'borderWidth': surface.borderWidth,
        'paintTopSheen': surface.paintTopSheen,
        'useBackdropBlur': surface.useBackdropBlur,
        'backgroundType': surface.backgroundType.name,
        'colors': colors.toScriptMap(),
        'radii': radii.toScriptMap(),
        'spacing': spacing.toScriptMap(),
        'typography': typography.toScriptMap(),
      };

  /// Builds a Flutter [ThemeData] aligned with this Mini-App theme's colors and
  /// typography so Material/Cupertino descendants inherit consistent tokens.
  ThemeData toMaterialTheme() {
    final scheme = ColorScheme(
      brightness: brightness,
      primary: colors.primary,
      onPrimary: colors.onPrimary,
      secondary: colors.primary,
      onSecondary: colors.onPrimary,
      error: colors.error,
      onError: MiniAppThemeColorUtils.accessibleOnColor(colors.error),
      surface: colors.background,
      onSurface: colors.text,
      surfaceContainerHighest: colors.surfaceSolid,
      onSurfaceVariant: colors.textSecondary,
      outline: colors.borderStrong,
      outlineVariant: colors.border,
    );
    final rawText =
        (isDark ? Typography.material2021().white : Typography.material2021().black)
            .apply(
      bodyColor: colors.text,
      displayColor: colors.text,
      fontFamily: typography.fontFamilyName,
    );
    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: colors.background,
      textTheme: rawText,
      cupertinoOverrideTheme: CupertinoThemeData(
        brightness: brightness,
        primaryColor: colors.primary,
        scaffoldBackgroundColor: colors.background,
        textTheme: CupertinoTextThemeData(
          primaryColor: colors.primary,
          textStyle: TextStyle(
            color: colors.text,
            fontFamily: typography.fontFamilyName,
            height: typography.bodyLineHeight,
          ),
        ),
      ),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MiniAppThemeData &&
          preset == other.preset &&
          brightness == other.brightness &&
          surfaceStyle == other.surfaceStyle &&
          requestedSurfaceStyle == other.requestedSurfaceStyle &&
          density == other.density &&
          fontFamily == other.fontFamily &&
          highContrast == other.highContrast &&
          reduceTransparency == other.reduceTransparency &&
          reduceMotion == other.reduceMotion &&
          glassTier == other.glassTier &&
          floatingGlassTier == other.floatingGlassTier &&
          allowUserOverride == other.allowUserOverride &&
          radiusScale == other.radiusScale &&
          typographyScale == other.typographyScale &&
          colors == other.colors &&
          radii == other.radii &&
          spacing == other.spacing &&
          typography == other.typography &&
          surface == other.surface;

  @override
  int get hashCode => Object.hash(
        preset,
        brightness,
        surfaceStyle,
        requestedSurfaceStyle,
        density,
        fontFamily,
        highContrast,
        reduceTransparency,
        reduceMotion,
        glassTier,
        floatingGlassTier,
        allowUserOverride,
        radiusScale,
        typographyScale,
        colors,
        radii,
        spacing,
        typography,
        surface,
      );
}

/// 4-layer deterministic theme resolver for GrassBag Mini-Apps.
///
/// Precedence (low -> high):
/// 1. Host environment baseline ([hostBrightness], [hostTokens], [hostGlassTier])
/// 2. Mini-App declarative config ([config] + [legacyAccent] fallback)
/// 3. Runtime code override ([runtimeOverride], e.g. `<ThemeProvider>`)
/// 4. End-user preference override ([userOverride], gated by `allowUserOverride`)
///    + mandatory accessibility/performance guardrails ([highContrast],
///    [reduceTransparency], [solidTier], [reduceMotion]).
abstract final class MiniAppThemeResolver {
  static MiniAppThemeData resolve({
    MiniAppThemeConfig? config,
    String? legacyAccent,
    MiniAppUserThemeOverride? userOverride,
    MiniAppThemeConfig? runtimeOverride,
    Brightness hostBrightness = Brightness.light,
    GrassBagTokens? hostTokens,
    GrassBagGlassTier hostGlassTier = GrassBagGlassTier.liquid,
    bool highContrast = false,
    bool reduceTransparency = false,
    bool solidTier = false,
    bool reduceMotion = false,
  }) {
    // Layer 2: declarative package config (defaulting to liquidGlass) + legacy accent fallback.
    final baseConfig = (config ?? MiniAppThemeConfig.liquidGlassDefault)
        .sanitized()
        .withFallbackAccent(legacyAccent);

    // Layer 3: optional runtime <ThemeProvider> override.
    final mergedConfig =
        runtimeOverride != null ? baseConfig.merge(runtimeOverride) : baseConfig;

    // Layer 4: user override (stylistic fields strictly gated by allowUserOverride).
    final allowOverride = mergedConfig.allowUserOverride;
    final activeUser = (allowOverride && userOverride != null)
        ? userOverride
        : MiniAppUserThemeOverride.none;

    final effectivePreset = activeUser.preset ?? mergedConfig.preset;
    final effectiveColorScheme =
        activeUser.colorScheme ?? mergedConfig.colorScheme;
    final effectiveDensity = activeUser.density ?? mergedConfig.density;

    // Resolve effective brightness.
    final hostResolvedBrightness = hostTokens != null
        ? (hostTokens.isDark ? Brightness.dark : Brightness.light)
        : hostBrightness;
    final effectiveBrightness = switch (effectiveColorScheme) {
      MiniAppColorSchemePreference.light => Brightness.light,
      MiniAppColorSchemePreference.dark => Brightness.dark,
      MiniAppColorSchemePreference.system => hostResolvedBrightness,
    };
    final isDark = effectiveBrightness == Brightness.dark;

    // Mandatory accessibility & host performance guardrails (NEVER bypassed).
    final effectiveReduceTransparency = reduceTransparency ||
        solidTier ||
        hostGlassTier == GrassBagGlassTier.solid ||
        (userOverride?.forceReduceTransparency == true);

    // Resolve preset baseline defaults.
    final presetSpec = _presetSpecFor(effectivePreset, isDark: isDark);

    // Resolve requested surface style, numeric scales, font family.
    // Note: if the user switched presets away from the app's configured preset,
    // use the new preset's surfaceStyle unless the user also specified one.
    final userSwitchedPreset =
        activeUser.preset != null && activeUser.preset != mergedConfig.preset;
    final requestedSurfaceStyle = activeUser.surfaceStyle ??
        (userSwitchedPreset ? presetSpec.surfaceStyle : mergedConfig.surfaceStyle) ??
        presetSpec.surfaceStyle;

    final clampedRadiusScale = MiniAppThemeConfig.clampRadiusScale(
      mergedConfig.radiusScale ?? presetSpec.radiusScale,
    );
    final clampedTypographyScale = MiniAppThemeConfig.clampTypographyScale(
      mergedConfig.typographyScale ?? 1.0,
    );
    final effectiveFontFamily =
        (userSwitchedPreset ? presetSpec.fontFamily : mergedConfig.fontFamily) ??
            presetSpec.fontFamily;

    // Determine effective surface style after mandatory a11y/tier guardrails.
    final bool forceSolid = highContrast || effectiveReduceTransparency;
    final MiniAppSurfaceStyle effectiveSurfaceStyle =
        forceSolid ? MiniAppSurfaceStyle.solid : requestedSurfaceStyle;

    final bool supportsTranslucency = !forceSolid &&
        (effectiveSurfaceStyle == MiniAppSurfaceStyle.liquidGlass ||
            effectiveSurfaceStyle == MiniAppSurfaceStyle.frosted);

    final double rawBlur = mergedConfig.glassBlur ?? presetSpec.glassBlur;
    final double effectiveBlur = supportsTranslucency
        ? MiniAppThemeConfig.clampGlassBlur(rawBlur)
        : 0.0;

    final double rawOpacity =
        mergedConfig.glassOpacity ?? presetSpec.glassOpacity;
    final double effectiveOpacity = supportsTranslucency
        ? MiniAppThemeConfig.clampGlassOpacity(rawOpacity)
        : 1.0;

    final GrassBagGlassTier effectiveGlassTier = forceSolid || !supportsTranslucency
        ? GrassBagGlassTier.solid
        : (effectiveSurfaceStyle == MiniAppSurfaceStyle.frosted ||
                hostGlassTier == GrassBagGlassTier.frosted
            ? GrassBagGlassTier.frosted
            : GrassBagGlassTier.liquid);
    final GrassBagGlassTier effectiveFloatingGlassTier =
        forceSolid ? GrassBagGlassTier.solid : hostGlassTier;

    // Resolve accent color (userOverride -> runtime/config accentColor -> legacyAccent -> preset default).
    final Color? userAccent = activeUser.accentColor != null
        ? MiniAppThemeColorUtils.parseColor(activeUser.accentColor,
            isDark: isDark)
        : null;
    final Color? configAccent = mergedConfig.accentColor != null
        ? MiniAppThemeColorUtils.parseColor(mergedConfig.accentColor,
            isDark: isDark)
        : null;
    final Color? legacyParsedAccent = legacyAccent != null
        ? MiniAppThemeColorUtils.parseColor(legacyAccent, isDark: isDark)
        : null;

    // For liquidGlass, if a known GrassBagAccent name was resolved, pull the
    // exact OKLCH-calibrated host token ladder for bg/glow harmony!
    final GrassBagAccent? matchedGbAccent =
        MiniAppThemeColorUtils.tryParseGrassBagAccent(
      userAccent != null
          ? activeUser.accentColor
          : (configAccent != null ? mergedConfig.accentColor : legacyAccent),
    );
    final GrassBagTokens? calibratedGbTokens =
        (effectivePreset == MiniAppThemePreset.liquidGlass &&
                matchedGbAccent != null)
            ? GrassBagTokens.resolve(
                matchedGbAccent,
                effectiveBrightness,
                highContrast: highContrast,
              )
            : null;

    // Start from preset palette (or OKLCH-calibrated GrassBagTokens for liquidGlass).
    var primary = userAccent ??
        configAccent ??
        legacyParsedAccent ??
        calibratedGbTokens?.primary ??
        presetSpec.primary;
    var background = calibratedGbTokens?.bgSolid ?? presetSpec.background;
    var backgroundTop = calibratedGbTokens?.bgTop ?? presetSpec.backgroundTop;
    var backgroundBottom =
        calibratedGbTokens?.bgBottom ?? presetSpec.backgroundBottom;
    var backgroundGrouped =
        calibratedGbTokens?.bgGrouped ?? presetSpec.backgroundGrouped;
    var glowPrimary = calibratedGbTokens?.glowTopRight ??
        (effectivePreset == MiniAppThemePreset.liquidGlass
            ? primary.withValues(alpha: isDark ? 0.24 : 0.28)
            : presetSpec.glowPrimary);
    var glowSecondary = calibratedGbTokens?.glowBottomLeft ??
        (effectivePreset == MiniAppThemePreset.liquidGlass
            ? Color.lerp(primary, presetSpec.glowSecondary, 0.55)!
                .withValues(alpha: isDark ? 0.20 : 0.24)
            : presetSpec.glowSecondary);
    var surfaceSolid = calibratedGbTokens?.cardSolid ?? presetSpec.surfaceSolid;
    var surfaceSecondary =
        calibratedGbTokens?.fill1 ?? presetSpec.surfaceSecondary;
    var border = presetSpec.border;
    var borderStrong = calibratedGbTokens?.sepStrong ?? presetSpec.borderStrong;
    var text = calibratedGbTokens?.text ?? presetSpec.text;
    var textSecondary = calibratedGbTokens?.text2 ?? presetSpec.textSecondary;
    var textMuted = calibratedGbTokens?.text3 ?? presetSpec.textMuted;
    var ok = calibratedGbTokens?.ok ?? presetSpec.ok;
    var warn = calibratedGbTokens?.warn ?? presetSpec.warn;
    var error = calibratedGbTokens?.err ?? presetSpec.error;

    // Apply declarative background config if provided.
    final bgConfig = mergedConfig.background;
    final bgType = bgConfig?.type ?? presetSpec.backgroundType;
    final bgTone = isDark ? bgConfig?.dark : bgConfig?.light;
    if (bgTone != null) {
      if (bgTone.solid != null) {
        background = bgTone.solid!;
        if (bgTone.top == null) backgroundTop = bgTone.solid!;
        if (bgTone.bottom == null) backgroundBottom = bgTone.solid!;
      }
      if (bgTone.top != null) backgroundTop = bgTone.top!;
      if (bgTone.bottom != null) backgroundBottom = bgTone.bottom!;
      if (bgTone.glow != null) glowPrimary = bgTone.glow!;
      if (bgTone.glowSecondary != null) glowSecondary = bgTone.glowSecondary!;
    }

    // Apply declarative light/dark palette overrides (Layer 2/3).
    final activePalette =
        isDark ? mergedConfig.darkPalette : mergedConfig.lightPalette;
    Color? explicitOnPrimary;
    Color? explicitSurface;
    if (activePalette != null && !activePalette.isEmpty) {
      if (activePalette.primary != null && userAccent == null) {
        primary = activePalette.primary!;
      }
      if (activePalette.onPrimary != null && userAccent == null) {
        explicitOnPrimary = activePalette.onPrimary!;
      }
      if (activePalette.surface != null) {
        explicitSurface = activePalette.surface!;
        surfaceSolid = activePalette.surface!.withValues(alpha: 1.0);
      }
      if (activePalette.surfaceSecondary != null) {
        surfaceSecondary = activePalette.surfaceSecondary!;
      }
      if (activePalette.background != null) {
        background = activePalette.background!;
        if (bgTone?.top == null) backgroundTop = background;
        if (bgTone?.bottom == null) backgroundBottom = background;
      }
      if (activePalette.text != null) text = activePalette.text!;
      if (activePalette.textSecondary != null) {
        textSecondary = activePalette.textSecondary!;
      }
      if (activePalette.textMuted != null) textMuted = activePalette.textMuted!;
      if (activePalette.border != null) border = activePalette.border!;
      if (activePalette.borderStrong != null) {
        borderStrong = activePalette.borderStrong!;
      }
      if (activePalette.ok != null) ok = activePalette.ok!;
      if (activePalette.warn != null) warn = activePalette.warn!;
      if (activePalette.error != null) error = activePalette.error!;
    }

    // Compute translucent vs solid surface fills strictly obeying U2/R4-U6/R5-U7
    // neutral translucent frosted standard (and forced solid fallback!).
    Color surface;
    Color floatingSurface;
    if (forceSolid || !supportsTranslucency) {
      surface = surfaceSolid;
      floatingSurface = surfaceSolid;
    } else if (explicitSurface != null) {
      surface = explicitSurface.a < 1.0
          ? explicitSurface.withValues(
              alpha: MiniAppThemeConfig.clampGlassOpacity(explicitSurface.a),
            )
          : explicitSurface.withValues(alpha: effectiveOpacity);
      floatingSurface = surfaceSolid.withValues(
        alpha: math.min(0.92, effectiveOpacity + 0.08),
      );
    } else if (effectiveSurfaceStyle == MiniAppSurfaceStyle.liquidGlass) {
      // Exact approved R4-U6 / R5-U7 neutral frosted surface formula:
      // Light: white @ glassOpacity (default 0.78)
      // Dark:  lerp(cardSolid, white, 0.04) @ glassOpacity (default 0.70)
      surface = isDark
          ? Color.lerp(surfaceSolid, const Color(0xFFFFFFFF), 0.04)!
              .withValues(alpha: effectiveOpacity)
          : const Color(0xFFFFFFFF).withValues(alpha: effectiveOpacity);
      floatingSurface = isDark
          ? Color.lerp(surfaceSolid, const Color(0xFFFFFFFF), 0.06)!
              .withValues(alpha: math.min(0.88, effectiveOpacity + 0.08))
          : const Color(0xFFFFFFFF)
              .withValues(alpha: math.min(0.90, effectiveOpacity + 0.06));
    } else {
      // Frosted surface style.
      final frostedAlpha = math.min(0.94, effectiveOpacity + 0.06);
      surface = surfaceSolid.withValues(alpha: frostedAlpha);
      floatingSurface = surfaceSolid.withValues(
        alpha: math.min(0.96, frostedAlpha + 0.04),
      );
    }

    // High-contrast elevation: crisp 1px borders, opaque surfaces, boosted text
    // readability, and WCAG-verified primary & foreground colors.
    final double borderWidth = highContrast ? 1.0 : 0.5;
    if (highContrast) {
      surface = surfaceSolid;
      floatingSurface = surfaceSolid;
      border = isDark ? const Color(0x66FFFFFF) : const Color(0x6E0E1E32);
      borderStrong = isDark ? const Color(0x99FFFFFF) : const Color(0x9E0E1E32);
      text = MiniAppThemeColorUtils.ensureContrast(
        text,
        surfaceSolid,
        minRatio: MiniAppThemeColorUtils.kWcagAaaContrast,
      );
      textSecondary = MiniAppThemeColorUtils.ensureContrast(
        Color.lerp(textSecondary, text, 0.35)!,
        surfaceSolid,
        minRatio: MiniAppThemeColorUtils.kWcagAaContrast,
      );
      textMuted = MiniAppThemeColorUtils.ensureContrast(
        Color.lerp(textMuted, text, 0.45)!,
        surfaceSolid,
        minRatio: MiniAppThemeColorUtils.kWcagAaContrast,
      );
      primary = MiniAppThemeColorUtils.ensureContrast(
        primary,
        surfaceSolid,
        minRatio: MiniAppThemeColorUtils.kWcagAaContrast,
      );
    } else {
      // Even in normal mode, ensure primary body text meets WCAG AA >= 4.5:1
      // against the effective card surface.
      text = MiniAppThemeColorUtils.ensureContrast(
        text,
        surfaceSolid,
        minRatio: MiniAppThemeColorUtils.kWcagAaContrast,
      );
    }

    // WCAG-verified onPrimary for primary buttons on ANY custom accent color.
    final Color onPrimary = explicitOnPrimary != null &&
            MiniAppThemeColorUtils.contrastRatio(explicitOnPrimary, primary) >=
                MiniAppThemeColorUtils.kWcagAaContrast
        ? explicitOnPrimary
        : MiniAppThemeColorUtils.accessibleOnColor(primary);

    final Color primaryHi = isDark
        ? Color.lerp(primary, const Color(0xFFFFFFFF), 0.16)!
        : Color.lerp(primary, const Color(0xFF000000), 0.10)!;
    final Color primarySoft = primary.withValues(
      alpha: highContrast ? (isDark ? 0.32 : 0.24) : (isDark ? 0.22 : 0.14),
    );
    final Color okSoft = ok.withValues(alpha: isDark ? 0.24 : 0.14);
    final Color warnSoft = warn.withValues(alpha: isDark ? 0.24 : 0.16);
    final Color errorSoft = error.withValues(alpha: isDark ? 0.24 : 0.14);

    // Frosted icon badge tokens aligned with R4-U6 / R5-U7 restrained badges.
    final Color badgeForeground =
        isDark ? Color.lerp(primary, const Color(0xFFFFFFFF), 0.24)! : primary;
    final Color badgeBackground = highContrast
        ? primary.withValues(alpha: isDark ? 0.28 : 0.18)
        : primary.withValues(alpha: isDark ? 0.16 : 0.10);
    final Color badgeBorder = highContrast
        ? primary.withValues(alpha: isDark ? 0.55 : 0.45)
        : primary.withValues(alpha: isDark ? 0.24 : 0.16);

    final colors = MiniAppThemeColors(
      primary: primary,
      primaryHi: primaryHi,
      onPrimary: onPrimary,
      primarySoft: primarySoft,
      background: background,
      backgroundTop: backgroundTop,
      backgroundBottom: backgroundBottom,
      backgroundGrouped: backgroundGrouped,
      glowPrimary: glowPrimary,
      glowSecondary: glowSecondary,
      surface: surface,
      surfaceSolid: surfaceSolid,
      surfaceSecondary: surfaceSecondary,
      floatingSurface: floatingSurface,
      border: border,
      borderStrong: borderStrong,
      text: text,
      textSecondary: textSecondary,
      textMuted: textMuted,
      ok: ok,
      okSoft: okSoft,
      warn: warn,
      warnSoft: warnSoft,
      error: error,
      errorSoft: errorSoft,
      badgeBackground: badgeBackground,
      badgeBorder: badgeBorder,
      badgeForeground: badgeForeground,
    );

    final radii = MiniAppThemeRadii.scaled(clampedRadiusScale);
    final spacing = MiniAppThemeSpacing.forDensity(effectiveDensity);
    final typography = MiniAppThemeTypography(
      fontFamily: effectiveFontFamily,
      fontFamilyName: effectiveFontFamily.platformFontFamily,
      scale: clampedTypographyScale,
      bodyLineHeight: presetSpec.bodyLineHeight,
    );

    final surfaceRecipe = MiniAppSurfaceRecipe(
      requestedStyle: requestedSurfaceStyle,
      effectiveStyle: effectiveSurfaceStyle,
      glassBlur: effectiveBlur,
      glassOpacity: effectiveOpacity,
      borderWidth: borderWidth,
      paintTopSheen: false,
      useHeavyShadow: false,
      useBackdropBlur: supportsTranslucency && effectiveBlur > 0.0,
      backgroundType: bgType,
      backgroundImageAsset: bgConfig?.imageAsset,
    );

    return MiniAppThemeData(
      preset: effectivePreset,
      brightness: effectiveBrightness,
      surfaceStyle: effectiveSurfaceStyle,
      requestedSurfaceStyle: requestedSurfaceStyle,
      density: effectiveDensity,
      fontFamily: effectiveFontFamily,
      highContrast: highContrast,
      reduceTransparency: effectiveReduceTransparency,
      reduceMotion: reduceMotion,
      glassTier: effectiveGlassTier,
      floatingGlassTier: effectiveFloatingGlassTier,
      allowUserOverride: allowOverride,
      radiusScale: clampedRadiusScale,
      typographyScale: clampedTypographyScale,
      colors: colors,
      radii: radii,
      spacing: spacing,
      typography: typography,
      surface: surfaceRecipe,
    );
  }

  static _PresetSpec _presetSpecFor(
    MiniAppThemePreset preset, {
    required bool isDark,
  }) {
    return switch (preset) {
      MiniAppThemePreset.liquidGlass => isDark
          ? const _PresetSpec(
              surfaceStyle: MiniAppSurfaceStyle.liquidGlass,
              glassBlur: 20.0,
              glassOpacity: 0.70,
              radiusScale: 1.0,
              fontFamily: MiniAppFontFamily.system,
              bodyLineHeight: 1.42,
              backgroundType: MiniAppBackgroundType.ambientGradient,
              primary: Color(0xFF56B0EE),
              background: Color(0xFF192130),
              backgroundTop: Color(0xFF1B2333),
              backgroundBottom: Color(0xFF121824),
              backgroundGrouped: Color(0xFF161D2A),
              glowPrimary: Color(0x404DA6E8),
              glowSecondary: Color(0x386B7FE3),
              surfaceSolid: Color(0xFF242D3E),
              surfaceSecondary: Color(0x14FFFFFF),
              border: Color(0x14FFFFFF),
              borderStrong: Color(0x26FFFFFF),
              text: Color(0xFFEFF2F7),
              textSecondary: Color(0xFFBAC4D4),
              textMuted: Color(0xFFA8B5C9),
              ok: Color(0xFF46C98C),
              warn: Color(0xFFF0B24C),
              error: Color(0xFFFF8582),
            )
          : const _PresetSpec(
              surfaceStyle: MiniAppSurfaceStyle.liquidGlass,
              glassBlur: 20.0,
              glassOpacity: 0.78,
              radiusScale: 1.0,
              fontFamily: MiniAppFontFamily.system,
              bodyLineHeight: 1.42,
              backgroundType: MiniAppBackgroundType.ambientGradient,
              primary: Color(0xFF1F5F87),
              background: Color(0xFFF4F7FB),
              backgroundTop: Color(0xFFF2F6FB),
              backgroundBottom: Color(0xFFEEF3F9),
              backgroundGrouped: Color(0xFFEDF2F8),
              glowPrimary: Color(0x6490C5EC),
              glowSecondary: Color(0x56B9C9EC),
              surfaceSolid: Color(0xFFFFFFFF),
              surfaceSecondary: Color(0x11162E42),
              border: Color(0x140E1E32),
              borderStrong: Color(0x2C162E42),
              text: Color(0xFF0F1D29),
              textSecondary: Color(0xFF3A4F61),
              textMuted: Color(0xFF506678),
              ok: Color(0xFF117A4B),
              warn: Color(0xFF9A5508),
              error: Color(0xFFAD312D),
            ),
      MiniAppThemePreset.minimalFlat => isDark
          ? const _PresetSpec(
              surfaceStyle: MiniAppSurfaceStyle.outlined,
              glassBlur: 0.0,
              glassOpacity: 1.0,
              radiusScale: 0.8,
              fontFamily: MiniAppFontFamily.system,
              bodyLineHeight: 1.44,
              backgroundType: MiniAppBackgroundType.solid,
              primary: Color(0xFFE5E7EB),
              background: Color(0xFF111318),
              backgroundTop: Color(0xFF111318),
              backgroundBottom: Color(0xFF111318),
              backgroundGrouped: Color(0xFF16181F),
              glowPrimary: Color(0x00000000),
              glowSecondary: Color(0x00000000),
              surfaceSolid: Color(0xFF181B22),
              surfaceSecondary: Color(0xFF20242E),
              border: Color(0x1FFFFFFF),
              borderStrong: Color(0x36FFFFFF),
              text: Color(0xFFF4F5F7),
              textSecondary: Color(0xFFB4B9C4),
              textMuted: Color(0xFF8B92A0),
              ok: Color(0xFF34D399),
              warn: Color(0xFFFBBF24),
              error: Color(0xFFF87171),
            )
          : const _PresetSpec(
              surfaceStyle: MiniAppSurfaceStyle.outlined,
              glassBlur: 0.0,
              glassOpacity: 1.0,
              radiusScale: 0.8,
              fontFamily: MiniAppFontFamily.system,
              bodyLineHeight: 1.44,
              backgroundType: MiniAppBackgroundType.solid,
              primary: Color(0xFF18181B),
              background: Color(0xFFFAFAFA),
              backgroundTop: Color(0xFFFAFAFA),
              backgroundBottom: Color(0xFFFAFAFA),
              backgroundGrouped: Color(0xFFF4F4F5),
              glowPrimary: Color(0x00000000),
              glowSecondary: Color(0x00000000),
              surfaceSolid: Color(0xFFFFFFFF),
              surfaceSecondary: Color(0xFFF4F4F6),
              border: Color(0x1F18181B),
              borderStrong: Color(0x3318181B),
              text: Color(0xFF111318),
              textSecondary: Color(0xFF4B5563),
              textMuted: Color(0xFF6B7280),
              ok: Color(0xFF0F766E),
              warn: Color(0xFFB45309),
              error: Color(0xFFB91C1C),
            ),
      MiniAppThemePreset.editorial => isDark
          ? const _PresetSpec(
              surfaceStyle: MiniAppSurfaceStyle.solid,
              glassBlur: 0.0,
              glassOpacity: 1.0,
              radiusScale: 0.65,
              fontFamily: MiniAppFontFamily.editorial,
              bodyLineHeight: 1.55,
              backgroundType: MiniAppBackgroundType.ambientGradient,
              primary: Color(0xFFE08B67),
              background: Color(0xFF191714),
              backgroundTop: Color(0xFF1A1815),
              backgroundBottom: Color(0xFF13110F),
              backgroundGrouped: Color(0xFF151310),
              glowPrimary: Color(0x2E3A281E),
              glowSecondary: Color(0x22302218),
              surfaceSolid: Color(0xFF24201C),
              surfaceSecondary: Color(0xFF2E2924),
              border: Color(0x1AF5EFE6),
              borderStrong: Color(0x30F5EFE6),
              text: Color(0xFFF5EFE6),
              textSecondary: Color(0xFFB8ADA2),
              textMuted: Color(0xFF968B80),
              ok: Color(0xFF6BCB97),
              warn: Color(0xFFEAB354),
              error: Color(0xFFF0807A),
            )
          : const _PresetSpec(
              surfaceStyle: MiniAppSurfaceStyle.solid,
              glassBlur: 0.0,
              glassOpacity: 1.0,
              radiusScale: 0.65,
              fontFamily: MiniAppFontFamily.editorial,
              bodyLineHeight: 1.55,
              backgroundType: MiniAppBackgroundType.ambientGradient,
              primary: Color(0xFFB85D3B),
              background: Color(0xFFFBF8F3),
              backgroundTop: Color(0xFFFBF8F3),
              backgroundBottom: Color(0xFFF4EFE6),
              backgroundGrouped: Color(0xFFF2ECE1),
              glowPrimary: Color(0x38E8D5C4),
              glowSecondary: Color(0x28DCC6B0),
              surfaceSolid: Color(0xFFFFFFFF),
              surfaceSecondary: Color(0xFFF5F0E8),
              border: Color(0x1A1F1A17),
              borderStrong: Color(0x2E1F1A17),
              text: Color(0xFF1F1A17),
              textSecondary: Color(0xFF5C524B),
              textMuted: Color(0xFF786D65),
              ok: Color(0xFF26734D),
              warn: Color(0xFFA05B12),
              error: Color(0xFFB23831),
            ),
      MiniAppThemePreset.solidNative => isDark
          ? const _PresetSpec(
              surfaceStyle: MiniAppSurfaceStyle.solid,
              glassBlur: 0.0,
              glassOpacity: 1.0,
              radiusScale: 0.9,
              fontFamily: MiniAppFontFamily.system,
              bodyLineHeight: 1.40,
              backgroundType: MiniAppBackgroundType.solid,
              primary: Color(0xFF0A84FF),
              background: Color(0xFF000000),
              backgroundTop: Color(0xFF000000),
              backgroundBottom: Color(0xFF000000),
              backgroundGrouped: Color(0xFF0C0C0E),
              glowPrimary: Color(0x00000000),
              glowSecondary: Color(0x00000000),
              surfaceSolid: Color(0xFF1C1C1E),
              surfaceSecondary: Color(0xFF2C2C2E),
              border: Color(0x26EBEBF5),
              borderStrong: Color(0x40EBEBF5),
              text: Color(0xFFFFFFFF),
              textSecondary: Color(0xFFB8B8C2),
              textMuted: Color(0xFF8E8E93),
              ok: Color(0xFF30D158),
              warn: Color(0xFFFFD60A),
              error: Color(0xFFFF453A),
            )
          : const _PresetSpec(
              surfaceStyle: MiniAppSurfaceStyle.solid,
              glassBlur: 0.0,
              glassOpacity: 1.0,
              radiusScale: 0.9,
              fontFamily: MiniAppFontFamily.system,
              bodyLineHeight: 1.40,
              backgroundType: MiniAppBackgroundType.solid,
              primary: Color(0xFF007AFF),
              background: Color(0xFFF2F2F7),
              backgroundTop: Color(0xFFF2F2F7),
              backgroundBottom: Color(0xFFF2F2F7),
              backgroundGrouped: Color(0xFFE5E5EA),
              glowPrimary: Color(0x00000000),
              glowSecondary: Color(0x00000000),
              surfaceSolid: Color(0xFFFFFFFF),
              surfaceSecondary: Color(0xFFF2F2F7),
              border: Color(0x1F3C3C43),
              borderStrong: Color(0x363C3C43),
              text: Color(0xFF1C1C1E),
              textSecondary: Color(0xFF48484A),
              textMuted: Color(0xFF6C6C70),
              ok: Color(0xFF248A3D),
              warn: Color(0xFFB25000),
              error: Color(0xFFD70015),
            ),
      MiniAppThemePreset.custom => isDark
          ? const _PresetSpec(
              surfaceStyle: MiniAppSurfaceStyle.frosted,
              glassBlur: 16.0,
              glassOpacity: 0.80,
              radiusScale: 1.0,
              fontFamily: MiniAppFontFamily.system,
              bodyLineHeight: 1.42,
              backgroundType: MiniAppBackgroundType.ambientGradient,
              primary: Color(0xFF56B0EE),
              background: Color(0xFF181C24),
              backgroundTop: Color(0xFF1B202A),
              backgroundBottom: Color(0xFF12161E),
              backgroundGrouped: Color(0xFF151921),
              glowPrimary: Color(0x3056B0EE),
              glowSecondary: Color(0x267B8DF5),
              surfaceSolid: Color(0xFF232936),
              surfaceSecondary: Color(0x18FFFFFF),
              border: Color(0x1AFFFFFF),
              borderStrong: Color(0x2EFFFFFF),
              text: Color(0xFFF1F4F9),
              textSecondary: Color(0xFFBCC4D4),
              textMuted: Color(0xFF99A4B8),
              ok: Color(0xFF46C98C),
              warn: Color(0xFFF0B24C),
              error: Color(0xFFFF8582),
            )
          : const _PresetSpec(
              surfaceStyle: MiniAppSurfaceStyle.frosted,
              glassBlur: 16.0,
              glassOpacity: 0.84,
              radiusScale: 1.0,
              fontFamily: MiniAppFontFamily.system,
              bodyLineHeight: 1.42,
              backgroundType: MiniAppBackgroundType.ambientGradient,
              primary: Color(0xFF1F5F87),
              background: Color(0xFFF5F7FA),
              backgroundTop: Color(0xFFF5F7FA),
              backgroundBottom: Color(0xFFEEF2F7),
              backgroundGrouped: Color(0xFFEDF1F6),
              glowPrimary: Color(0x4090C5EC),
              glowSecondary: Color(0x36B9C9EC),
              surfaceSolid: Color(0xFFFFFFFF),
              surfaceSecondary: Color(0x12162E42),
              border: Color(0x180E1E32),
              borderStrong: Color(0x2C162E42),
              text: Color(0xFF111C27),
              textSecondary: Color(0xFF3E5062),
              textMuted: Color(0xFF586B7D),
              ok: Color(0xFF117A4B),
              warn: Color(0xFF9A5508),
              error: Color(0xFFAD312D),
            ),
    };
  }
}

/// InheritedWidget scope supplying [MiniAppThemeData] uniformly to Phase 2
/// Mini-App component renderers and navigation shells.
class MiniAppThemeScope extends InheritedWidget {
  const MiniAppThemeScope({
    super.key,
    required this.theme,
    required super.child,
  });

  final MiniAppThemeData theme;

  /// Returns the nearest enclosing [MiniAppThemeData], or `null` if none exists.
  static MiniAppThemeData? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<MiniAppThemeScope>()
        ?.theme;
  }

  /// Returns the nearest enclosing [MiniAppThemeData], or resolves a default
  /// `liquidGlass` theme from ambient [MediaQuery] and [GrassBagTokens].
  static MiniAppThemeData of(BuildContext context) {
    final scoped = maybeOf(context);
    if (scoped != null) return scoped;
    final brightness =
        MediaQuery.maybePlatformBrightnessOf(context) ?? Brightness.light;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final hostTokens = Theme.of(context).extension<GrassBagTokens>();
    return MiniAppThemeResolver.resolve(
      hostBrightness: brightness,
      hostTokens: hostTokens,
      highContrast: highContrast,
      reduceMotion: reduceMotion,
    );
  }

  @override
  bool updateShouldNotify(MiniAppThemeScope oldWidget) =>
      theme != oldWidget.theme;
}

class _PresetSpec {
  const _PresetSpec({
    required this.surfaceStyle,
    required this.glassBlur,
    required this.glassOpacity,
    required this.radiusScale,
    required this.fontFamily,
    required this.bodyLineHeight,
    required this.backgroundType,
    required this.primary,
    required this.background,
    required this.backgroundTop,
    required this.backgroundBottom,
    required this.backgroundGrouped,
    required this.glowPrimary,
    required this.glowSecondary,
    required this.surfaceSolid,
    required this.surfaceSecondary,
    required this.border,
    required this.borderStrong,
    required this.text,
    required this.textSecondary,
    required this.textMuted,
    required this.ok,
    required this.warn,
    required this.error,
  });

  final MiniAppSurfaceStyle surfaceStyle;
  final double glassBlur;
  final double glassOpacity;
  final double radiusScale;
  final MiniAppFontFamily fontFamily;
  final double bodyLineHeight;
  final MiniAppBackgroundType backgroundType;
  final Color primary;
  final Color background;
  final Color backgroundTop;
  final Color backgroundBottom;
  final Color backgroundGrouped;
  final Color glowPrimary;
  final Color glowSecondary;
  final Color surfaceSolid;
  final Color surfaceSecondary;
  final Color border;
  final Color borderStrong;
  final Color text;
  final Color textSecondary;
  final Color textMuted;
  final Color ok;
  final Color warn;
  final Color error;
}

String _normalizeEnumKey(String raw) =>
    raw.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), '');

double? _tryParseFiniteDouble(Object? raw) {
  if (raw is num) {
    final d = raw.toDouble();
    return d.isFinite ? d : null;
  }
  if (raw is String) {
    final d = double.tryParse(raw.trim());
    return (d != null && d.isFinite) ? d : null;
  }
  return null;
}

double _clampFinite(
  double value,
  double min,
  double max, {
  required double fallback,
}) {
  if (!value.isFinite) return fallback.clamp(min, max);
  return value.clamp(min, max).toDouble();
}

String? _readCleanAccent(Object? raw, {String? fallback}) {
  if (raw is String) {
    final s = raw.trim();
    if (s.isNotEmpty && s.length <= 64) return s;
  }
  if (fallback != null) {
    final f = fallback.trim();
    if (f.isNotEmpty && f.length <= 64) return f;
  }
  return null;
}

double _round1(double v) => (v * 10.0).round() / 10.0;
