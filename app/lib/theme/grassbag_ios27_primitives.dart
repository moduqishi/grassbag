import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityData, GlassSurfaceStyle, InheritedGlassSurfaceStyle;

import '../ui_adapter/mini_app_theme.dart';
import 'grassbag_glass.dart';
import 'grassbag_theme.dart';

export 'grassbag_glass.dart' show GrassBagActivityIndicator;

/// Resolved Apple iOS 27 visual token snapshot combining [MiniAppThemeScope]
/// (when present) with host [GrassBagTokens] and system accessibility guardrails.
///
/// Used uniformly by the shared iOS 27 primitives, [FlutterImpellerUiBackend],
/// and rich Mini-App components so every widget renders authentically across
/// `liquidGlass`, `minimalFlat`, `editorial`, `solidNative`, and `custom` themes
/// without breaking standalone host usage when no [MiniAppThemeScope] is mounted.
@immutable
class GrassBagIos27Style {
  const GrassBagIos27Style({
    required this.miniTheme,
    required this.tokens,
    required this.isDark,
    required this.highContrast,
    required this.reduceTransparency,
    required this.reduceMotion,
    required this.preset,
    required this.surfaceStyle,
    required this.glassTier,
    required this.radiusScale,
    required this.typographyScale,
    required this.borderWidth,
    required this.fontFamily,
    required this.bodyLineHeight,
    required this.primary,
    required this.primaryHi,
    required this.onPrimary,
    required this.primarySoft,
    required this.background,
    required this.surface,
    required this.surfaceSolid,
    required this.surfaceSecondary,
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
  });

  final MiniAppThemeData? miniTheme;
  final GrassBagTokens tokens;
  final bool isDark;
  final bool highContrast;
  final bool reduceTransparency;
  final bool reduceMotion;
  final MiniAppThemePreset preset;
  final MiniAppSurfaceStyle surfaceStyle;
  final GrassBagGlassTier glassTier;
  final double radiusScale;
  final double typographyScale;
  final double borderWidth;
  final String? fontFamily;
  final double bodyLineHeight;

  final Color primary;
  final Color primaryHi;
  final Color onPrimary;
  final Color primarySoft;
  final Color background;
  final Color surface;
  final Color surfaceSolid;
  final Color surfaceSecondary;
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

  /// Resolves the active [GrassBagIos27Style] from the nearest
  /// [MiniAppThemeScope] (falling back smoothly to [GrassBagTokens] + default
  /// `liquidGlass` optics when mounted outside a Mini-App).
  static GrassBagIos27Style of(
    BuildContext context, {
    MiniAppSurfaceStyle? surfaceStyleOverride,
  }) {
    final mini = MiniAppThemeScope.maybeOf(context);
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final mqHighContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final highContrast = mqHighContrast || (mini?.highContrast ?? false);
    final reduceTransparency = GlassAccessibilityData.of(context).reduceTransparency ||
        (mini?.reduceTransparency ?? false) ||
        ambientTier == GrassBagGlassTier.solid;
    final reduceMotion =
        GrassBagMotion.reduceMotion(context) || (mini?.reduceMotion ?? false);
    final isDark = mini?.isDark ?? t.isDark;
    final preset = mini?.preset ?? MiniAppThemePreset.liquidGlass;

    final requestedStyle =
        surfaceStyleOverride ?? mini?.surfaceStyle ?? MiniAppSurfaceStyle.liquidGlass;
    final effectiveStyle = (highContrast || reduceTransparency)
        ? MiniAppSurfaceStyle.solid
        : requestedStyle;

    final effectiveTier = (highContrast ||
            reduceTransparency ||
            effectiveStyle == MiniAppSurfaceStyle.solid ||
            effectiveStyle == MiniAppSurfaceStyle.outlined)
        ? GrassBagGlassTier.solid
        : (effectiveStyle == MiniAppSurfaceStyle.frosted
            ? GrassBagGlassTier.frosted
            : (mini?.glassTier ?? ambientTier));

    final surfaceSolid = mini?.colors.surfaceSolid ?? t.cardSolid;
    final Color surface;
    if (effectiveStyle == MiniAppSurfaceStyle.solid ||
        effectiveStyle == MiniAppSurfaceStyle.outlined) {
      surface = surfaceSolid;
    } else if (mini != null && surfaceStyleOverride == null) {
      surface = mini.colors.surface;
    } else if (effectiveStyle == MiniAppSurfaceStyle.frosted) {
      surface = surfaceSolid.withValues(alpha: isDark ? 0.84 : 0.88);
    } else {
      surface = isDark
          ? Color.lerp(surfaceSolid, Colors.white, 0.04)!.withValues(alpha: 0.70)
          : Colors.white.withValues(alpha: 0.78);
    }

    final border = highContrast
        ? (mini?.colors.borderStrong ?? t.sepStrong)
        : (mini?.colors.border ??
            (isDark ? Colors.white.withValues(alpha: 0.08) : const Color(0x140E1E32)));
    final borderStrong = mini?.colors.borderStrong ?? t.sepStrong;

    return GrassBagIos27Style(
      miniTheme: mini,
      tokens: t,
      isDark: isDark,
      highContrast: highContrast,
      reduceTransparency: reduceTransparency,
      reduceMotion: reduceMotion,
      preset: preset,
      surfaceStyle: effectiveStyle,
      glassTier: effectiveTier,
      radiusScale: mini?.radiusScale ?? 1.0,
      typographyScale: mini?.typographyScale ?? 1.0,
      borderWidth: highContrast ? 1.0 : (mini?.surface.borderWidth ?? 0.5),
      fontFamily: mini?.typography.fontFamilyName,
      bodyLineHeight: mini?.typography.bodyLineHeight ?? 1.42,
      primary: mini?.colors.primary ?? t.primary,
      primaryHi: mini?.colors.primaryHi ?? t.primaryHi,
      onPrimary: mini?.colors.onPrimary ?? t.onPrimary,
      primarySoft: mini?.colors.primarySoft ?? t.primarySoft,
      background: mini?.colors.background ?? t.bgSolid,
      surface: surface,
      surfaceSolid: surfaceSolid,
      surfaceSecondary: mini?.colors.surfaceSecondary ?? t.fill1,
      border: border,
      borderStrong: borderStrong,
      text: mini?.colors.text ?? t.text,
      textSecondary: mini?.colors.textSecondary ?? t.text2,
      textMuted: mini?.colors.textMuted ?? t.text3,
      ok: mini?.colors.ok ?? t.ok,
      okSoft: mini?.colors.okSoft ?? t.okSoft,
      warn: mini?.colors.warn ?? t.warn,
      warnSoft: mini?.colors.warnSoft ?? t.warnSoft,
      error: mini?.colors.error ?? t.err,
      errorSoft: mini?.colors.errorSoft ?? t.errSoft,
    );
  }

  /// Scales a base corner radius by [radiusScale] while preserving clean bounds.
  double scaleRadius(double base, {double min = 4.0, double max = 999.0}) {
    if (base >= 900.0) return 999.0;
    return (base * radiusScale).clamp(min, max).toDouble();
  }

  /// Resolves the characteristic control corner radius for buttons/chips under
  /// the active preset (capsules for `liquidGlass`/`solidNative`, tailored
  /// rounded superellipses for `minimalFlat` and `editorial`).
  double controlRadius() {
    if (preset == MiniAppThemePreset.minimalFlat ||
        surfaceStyle == MiniAppSurfaceStyle.outlined) {
      return miniTheme?.radii.control ?? 10.0;
    }
    if (preset == MiniAppThemePreset.editorial) {
      return miniTheme?.radii.control ?? 8.5;
    }
    return 999.0;
  }

  /// Builds a [TextStyle] inheriting the active preset's font family and
  /// typography scale.
  TextStyle textStyle({
    required double fontSize,
    FontWeight? fontWeight,
    Color? color,
    double? letterSpacing,
    double? height,
    List<FontFeature>? fontFeatures,
  }) {
    final fallback = switch (fontFamily) {
      'Georgia' => const ['Songti SC', 'Hiragino Sans GB', 'PingFang SC'],
      'monospace' => const ['SF Mono', 'Menlo', 'Hiragino Sans GB'],
      'SF Pro Rounded' => const ['SFPro', 'Hiragino Sans GB', 'PingFang SC'],
      _ => null,
    };
    return TextStyle(
      fontSize: fontSize * typographyScale,
      fontWeight: fontWeight,
      color: color,
      letterSpacing: letterSpacing,
      height: height,
      fontFamily: fontFamily,
      fontFamilyFallback: fallback,
      fontFeatures: fontFeatures,
    );
  }
}

/// Restrained, theme-aware Apple iOS 27 neutral content surface.
///
/// Adapts seamlessly across all four [MiniAppSurfaceStyle] materials:
/// - `liquidGlass` / `frosted`: flat neutral translucent platter powered by
///   [GrassBagFresnelGlassSurface] (`elevated: false, paintTopSheen: false`,
///   zero `BackdropFilter` so 120Hz scrolling stays silky) + 0.5px uniform
///   hairline border;
/// - `outlined` (`minimalFlat`): crisp opaque surface + 0.5px architectural
///   outline with zero glass blur or specular effects;
/// - `solid` (`editorial`, `solidNative`, High Contrast, Reduce Transparency):
///   pure opaque superellipse card with understated hairline framing.
class GrassBagNeutralGlassCard extends StatelessWidget {
  const GrassBagNeutralGlassCard({
    super.key,
    required this.child,
    this.borderRadius,
    this.padding,
    this.surfaceStyle,
    this.onTap,
    this.onLongPress,
    this.backgroundColor,
    this.borderColor,
    this.borderWidth,
    this.clipBehavior = Clip.antiAlias,
  });

  final Widget child;
  final double? borderRadius;
  final EdgeInsetsGeometry? padding;
  final MiniAppSurfaceStyle? surfaceStyle;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;
  final Color? backgroundColor;
  final Color? borderColor;
  final double? borderWidth;
  final Clip clipBehavior;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(
      context,
      surfaceStyleOverride: surfaceStyle,
    );
    final resolvedRadius = borderRadius ?? style.miniTheme?.radii.lg ?? 20.0;
    final resolvedBorderWidth = borderWidth ?? style.borderWidth;
    final fill = backgroundColor ?? style.surface;
    final stroke = borderColor ?? style.border;

    Widget surface;
    final isGlass = style.surfaceStyle == MiniAppSurfaceStyle.liquidGlass ||
        style.surfaceStyle == MiniAppSurfaceStyle.frosted;

    if (isGlass && !style.highContrast && !style.reduceTransparency) {
      surface = GrassBagFresnelGlassSurface(
        borderRadius: resolvedRadius,
        padding: padding,
        elevated: false,
        paintTopSheen: false,
        tintColor: fill,
        clipBehavior: clipBehavior,
        child: child,
      );
      if (borderColor != null || borderWidth != null) {
        surface = DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: ShapeDecoration(
            shape: RoundedSuperellipseBorder(
              borderRadius: BorderRadius.circular(resolvedRadius),
              side: BorderSide(color: stroke, width: resolvedBorderWidth),
            ),
          ),
          child: surface,
        );
      }
    } else {
      Widget body = padding != null ? Padding(padding: padding!, child: child) : child;
      if (clipBehavior != Clip.none) {
        body = ClipRSuperellipse(
          borderRadius: BorderRadius.circular(resolvedRadius),
          clipBehavior: clipBehavior,
          child: body,
        );
      }
      surface = DecoratedBox(
        decoration: ShapeDecoration(
          color: fill,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(resolvedRadius),
            side: BorderSide(color: stroke, width: resolvedBorderWidth),
          ),
        ),
        child: body,
      );
    }

    surface = InheritedGlassSurfaceStyle(
      surfaceStyle: GlassSurfaceStyle.solid,
      child: surface,
    );

    if (onTap != null || onLongPress != null) {
      return GrassBagSpringTap(
        onTap: onTap ?? () {},
        onLongPress: onLongPress,
        pressedScale: 0.97,
        borderRadius: resolvedRadius,
        child: surface,
      );
    }
    return surface;
  }
}

/// Soft translucent superellipse icon badge aligned with Apple iOS 27's
/// restrained icon presentation (replacing heavy high-saturation solid blocks).
///
/// Default sizes: `40`, `44`, or `70` with continuous superellipse radius
/// `size * 0.30`. Automatically adapts fill, hairline rim, and foreground contrast
/// across `liquidGlass`, `frosted`, `outlined` (`minimalFlat`), and `solid`
/// (`editorial` / `solidNative` / High Contrast).
class GrassBagFrostedIconBadge extends StatelessWidget {
  const GrassBagFrostedIconBadge({
    super.key,
    this.icon,
    this.child,
    this.accent,
    this.size = 40.0,
    this.borderRadius,
    this.iconSize,
    this.surfaceStyle,
    this.neutral = false,
  }) : assert(
          icon != null || child != null,
          'Either icon or child must be provided.',
        );

  final IconData? icon;
  final Widget? child;
  final Color? accent;
  final double size;
  final double? borderRadius;
  final double? iconSize;
  final MiniAppSurfaceStyle? surfaceStyle;
  final bool neutral;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(
      context,
      surfaceStyleOverride: surfaceStyle,
    );
    final resolvedAccent = accent ?? style.primary;
    final resolvedRadius = borderRadius ??
        (size * 0.30 * style.radiusScale).clamp(6.0, size * 0.5).toDouble();
    final resolvedIconSize = iconSize ?? (size * 0.45);
    final fg = style.isDark
        ? Color.lerp(resolvedAccent, Colors.white, 0.24)!
        : resolvedAccent;

    final Color bg;
    final Color rim;
    final double rimWidth = style.highContrast ? 1.0 : 0.5;

    if (style.highContrast) {
      bg = neutral
          ? style.surfaceSolid
          : Color.alphaBlend(
              resolvedAccent.withValues(alpha: style.isDark ? 0.28 : 0.18),
              style.surfaceSolid,
            );
      rim = neutral
          ? style.borderStrong
          : resolvedAccent.withValues(alpha: style.isDark ? 0.55 : 0.45);
    } else if (style.surfaceStyle == MiniAppSurfaceStyle.outlined) {
      bg = neutral
          ? style.surfaceSolid
          : style.surfaceSecondary;
      rim = style.border;
    } else if (style.surfaceStyle == MiniAppSurfaceStyle.solid) {
      if (neutral) {
        bg = style.surfaceSolid;
        rim = style.border;
      } else {
        bg = Color.alphaBlend(
          resolvedAccent.withValues(alpha: style.isDark ? 0.16 : 0.10),
          style.surfaceSolid,
        );
        rim = style.preset == MiniAppThemePreset.editorial
            ? style.border
            : resolvedAccent.withValues(alpha: style.isDark ? 0.24 : 0.16);
      }
    } else {
      // liquidGlass / frosted
      if (neutral) {
        bg = style.isDark
            ? Colors.white.withValues(alpha: 0.08)
            : Colors.white.withValues(alpha: 0.80);
        rim = style.isDark
            ? Colors.white.withValues(alpha: 0.11)
            : const Color(0x180E1E32);
      } else {
        bg = style.isDark
            ? resolvedAccent.withValues(alpha: 0.16)
            : resolvedAccent.withValues(alpha: 0.10);
        rim = style.isDark
            ? resolvedAccent.withValues(alpha: 0.24)
            : resolvedAccent.withValues(alpha: 0.16);
      }
    }

    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: bg,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(resolvedRadius),
          side: BorderSide(color: rim, width: rimWidth),
        ),
      ),
      child: child ?? Icon(icon, size: resolvedIconSize, color: fg),
    );
  }
}

/// Restrained, theme-aware Apple iOS 27 action button shared across
/// [GrassBagFramelessEmptyState] and [FlutterImpellerUiBackend.buildButton].
///
/// Uses [GrassBagSpringTap] (`pressedScale: 0.97`), WCAG-verified foreground
/// contrast, native [GrassBagActivityIndicator] loading spinner, and preset-
/// specific radii & materials with zero muddy shadows or thick outlines.
enum GrassBagIos27ButtonStyle {
  primary,
  secondary,
  destructive,
  ghost,
}

class GrassBagIos27ActionButton extends StatelessWidget {
  const GrassBagIos27ActionButton({
    super.key,
    required this.label,
    required this.onTap,
    this.variant = GrassBagIos27ButtonStyle.secondary,
    this.icon,
    this.height = 40.0,
    this.padding,
    this.loading = false,
    this.expanded = false,
    this.enabled = true,
  });

  final String label;
  final VoidCallback? onTap;
  final GrassBagIos27ButtonStyle variant;
  final IconData? icon;
  final double height;
  final EdgeInsetsGeometry? padding;
  final bool loading;
  final bool expanded;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final active = enabled && !loading && onTap != null;
    final clampedH = height.clamp(32.0, 44.0).toDouble();
    final compact = clampedH <= 34.0;
    final radius = style.controlRadius();

    final Color bg;
    final Color fg;
    final BorderSide side;

    switch (variant) {
      case GrassBagIos27ButtonStyle.primary:
        bg = style.primary;
        fg = style.onPrimary;
        side = style.highContrast
            ? BorderSide(color: style.borderStrong, width: 1.0)
            : BorderSide.none;
      case GrassBagIos27ButtonStyle.destructive:
        bg = style.errorSoft;
        fg = style.isDark
            ? Color.lerp(style.error, Colors.white, 0.14)!
            : style.error;
        side = BorderSide(
          color: style.error.withValues(
            alpha: style.highContrast ? 0.55 : (style.isDark ? 0.28 : 0.20),
          ),
          width: style.borderWidth,
        );
      case GrassBagIos27ButtonStyle.ghost:
        bg = style.surfaceStyle == MiniAppSurfaceStyle.outlined
            ? Colors.transparent
            : style.primarySoft.withValues(
                alpha: style.isDark ? 0.16 : 0.10,
              );
        fg = style.isDark ? style.primaryHi : style.primary;
        side = style.surfaceStyle == MiniAppSurfaceStyle.outlined
            ? BorderSide(color: style.border, width: style.borderWidth)
            : BorderSide.none;
      case GrassBagIos27ButtonStyle.secondary:
        if (style.surfaceStyle == MiniAppSurfaceStyle.outlined) {
          bg = style.surfaceSolid;
          side = BorderSide(color: style.border, width: style.borderWidth);
        } else if (style.surfaceStyle == MiniAppSurfaceStyle.solid) {
          bg = style.surfaceSecondary;
          side = BorderSide(color: style.border, width: style.borderWidth);
        } else {
          bg = style.isDark
              ? Colors.white.withValues(alpha: 0.10)
              : Colors.white.withValues(alpha: 0.78);
          side = BorderSide(color: style.border, width: style.borderWidth);
        }
        fg = style.text;
    }

    final ShapeBorder shape = radius >= 900.0
        ? StadiumBorder(side: side)
        : RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(radius),
            side: side,
          );

    final resolvedPadding = padding ??
        EdgeInsets.symmetric(
          horizontal: compact ? 12.0 : (clampedH >= 42.0 ? 18.0 : 15.0),
        );

    final fontSize = compact ? 12.2 : (clampedH >= 42.0 ? 14.0 : 13.5);
    final iconSize = compact ? 14.0 : 15.5;

    final content = Container(
      height: clampedH,
      width: expanded ? double.infinity : null,
      padding: resolvedPadding,
      alignment: expanded ? Alignment.center : null,
      decoration: ShapeDecoration(
        color: bg,
        shape: shape,
      ),
      child: Row(
        mainAxisSize: expanded ? MainAxisSize.max : MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          if (loading) ...[
            GrassBagActivityIndicator(
              radius: compact ? 6.0 : 7.0,
              color: fg,
              animating: !style.reduceMotion,
            ),
            SizedBox(width: compact ? 6.0 : 7.0),
          ] else if (icon != null) ...[
            Icon(icon, size: iconSize, color: fg),
            SizedBox(width: compact ? 5.0 : 6.0),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style.textStyle(
                fontSize: fontSize,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.15,
                color: fg,
              ),
            ),
          ),
        ],
      ),
    );

    final Widget wrapped = active
        ? GrassBagSpringTap(
            onTap: () {
              if (variant == GrassBagIos27ButtonStyle.destructive) {
                GrassBagHaptics.destructive();
              } else if (variant == GrassBagIos27ButtonStyle.primary) {
                GrassBagHaptics.confirm();
              } else {
                GrassBagHaptics.selection();
              }
              onTap!();
            },
            pressedScale: 0.97,
            borderRadius: radius >= 900.0 ? clampedH * 0.5 : radius,
            child: content,
          )
        : Opacity(opacity: loading ? 0.78 : 0.46, child: content);

    return Semantics(
      button: true,
      enabled: active,
      label: label,
      child: wrapped,
    );
  }
}

/// Frameless Apple iOS 27 floating empty state rendered directly on the open
/// canvas with ZERO enclosing outer card:
/// - `70×70dp` [GrassBagFrostedIconBadge] (`21pt` continuous superellipse)
/// - `17.5pt w600` centered title
/// - `<= 2 lines` `13pt` muted subtitle
/// - optional restrained floating capsule primary / secondary CTAs (`38–40pt`)
class GrassBagFramelessEmptyState extends StatelessWidget {
  const GrassBagFramelessEmptyState({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.accentColor,
    this.actionLabel,
    this.actionIcon,
    this.onAction,
    this.primaryAction = true,
    this.secondaryActionLabel,
    this.secondaryActionIcon,
    this.onSecondaryAction,
    this.tier,
    this.padding = const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final Color? accentColor;
  final String? actionLabel;
  final IconData? actionIcon;
  final VoidCallback? onAction;
  final bool primaryAction;
  final String? secondaryActionLabel;
  final IconData? secondaryActionIcon;
  final VoidCallback? onSecondaryAction;
  final GrassBagGlassTier? tier;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final accent = accentColor ?? style.primary;
    final hasMain = actionLabel != null && actionLabel!.trim().isNotEmpty && onAction != null;
    final hasSecondary = secondaryActionLabel != null &&
        secondaryActionLabel!.trim().isNotEmpty &&
        onSecondaryAction != null;
    final badgeRadius = (21.0 * style.radiusScale).clamp(10.0, 28.0).toDouble();

    return Padding(
      padding: padding,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            GrassBagFrostedIconBadge(
              icon: icon,
              accent: accent,
              size: 70.0,
              borderRadius: badgeRadius,
              iconSize: 30.0,
            ),
            const SizedBox(height: 18),
            Text(
              title,
              textAlign: TextAlign.center,
              style: style.textStyle(
                fontSize: 17.5,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.3,
                height: 1.26,
                color: style.text,
              ),
            ),
            if (subtitle != null && subtitle!.trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 270),
                child: Text(
                  subtitle!.trim(),
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: style.textStyle(
                    fontSize: 13.0,
                    height: 1.42,
                    color: style.textMuted,
                  ),
                ),
              ),
            ],
            if (hasMain || hasSecondary) ...[
              const SizedBox(height: 20),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  if (hasMain)
                    GrassBagIos27ActionButton(
                      label: actionLabel!.trim(),
                      icon: actionIcon,
                      height: 40.0,
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      variant: primaryAction
                          ? GrassBagIos27ButtonStyle.primary
                          : GrassBagIos27ButtonStyle.secondary,
                      onTap: onAction,
                    ),
                  if (hasSecondary)
                    GrassBagIos27ActionButton(
                      label: secondaryActionLabel!.trim(),
                      icon: secondaryActionIcon,
                      height: 38.0,
                      padding: const EdgeInsets.symmetric(horizontal: 16),
                      variant: GrassBagIos27ButtonStyle.secondary,
                      onTap: onSecondaryAction,
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Pure alpha [ShaderMask] (`BlendMode.dstIn`) smoothly fading the leading
/// and/or trailing edges of horizontal scrollable chip rails and tab strips.
///
/// Leaves underlying canvas hues completely untouched across light, dark, warm
/// paper, and ambient gradient backdrops.
class GrassBagEdgeFadeMask extends StatelessWidget {
  const GrassBagEdgeFadeMask({
    super.key,
    required this.child,
    this.fadeStart = false,
    this.fadeEnd = true,
    this.fadeFraction = 0.10,
    this.fadeWidth,
  });

  final Widget child;
  final bool fadeStart;
  final bool fadeEnd;
  final double fadeFraction;
  final double? fadeWidth;

  @override
  Widget build(BuildContext context) {
    if (!fadeStart && !fadeEnd) return child;
    return ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (bounds) {
        final frac = (fadeWidth != null && bounds.width > 0)
            ? (fadeWidth! / bounds.width).clamp(0.02, 0.45).toDouble()
            : fadeFraction.clamp(0.02, 0.45).toDouble();
        final colors = <Color>[];
        final stops = <double>[];
        if (fadeStart) {
          colors.add(Colors.transparent);
          stops.add(0.0);
          colors.add(Colors.white);
          stops.add(frac);
        } else {
          colors.add(Colors.white);
          stops.add(0.0);
        }
        if (fadeEnd) {
          colors.add(Colors.white);
          stops.add(math.max(stops.last, 1.0 - frac));
          colors.add(Colors.transparent);
          stops.add(1.0);
        } else {
          colors.add(Colors.white);
          stops.add(1.0);
        }
        return LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: colors,
          stops: stops,
        ).createShader(bounds);
      },
      child: child,
    );
  }
}

/// Theme-aware accessible wrapper around [GrassBagActivityIndicator] adding a
/// live-region [Semantics] label and automatic [MiniAppThemeScope] color &
/// `reduceMotion` resolution — replacing Material [CircularProgressIndicator].
class GrassBagLoadingIndicator extends StatelessWidget {
  const GrassBagLoadingIndicator({
    super.key,
    this.radius = 10.0,
    this.color,
    this.animating = true,
    this.semanticLabel = '正在加载',
  });

  final double radius;
  final Color? color;
  final bool animating;
  final String semanticLabel;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final spinnerColor = color ??
        style.textSecondary.withValues(alpha: style.isDark ? 0.86 : 0.72);
    return Semantics(
      label: semanticLabel,
      liveRegion: true,
      child: GrassBagActivityIndicator(
        radius: radius,
        color: spinnerColor,
        animating: animating && !style.reduceMotion,
      ),
    );
  }
}
