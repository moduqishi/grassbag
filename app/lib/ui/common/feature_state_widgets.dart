import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';

/// Feature center presets for native Apple frameless loading indicators.
enum GrassBagFeatureSkeletonPreset {
  job,
  schedule,
  subagent,
  plugin,
}

/// Unified semantic tones for restrained feature-center status capsules.
enum GrassBagFeatureStatusTone {
  neutral,
  primary,
  success,
  warning,
  danger,
}

/// Restrained, contrast-calibrated Liquid Glass status capsule shared across
/// Jobs, Schedules, Subagents, and Plugins feature centers.
class GrassBagFeatureStatusPill extends StatelessWidget {
  const GrassBagFeatureStatusPill({
    super.key,
    required this.label,
    this.tone = GrassBagFeatureStatusTone.neutral,
    this.showDot = false,
    this.pulsing = false,
    this.icon,
    this.compact = false,
  });

  final String label;
  final GrassBagFeatureStatusTone tone;
  final bool showDot;
  final bool pulsing;
  final IconData? icon;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final (fg, bg) = switch (tone) {
      GrassBagFeatureStatusTone.primary => (
          t.primary,
          t.primary.withValues(alpha: t.isDark ? 0.20 : 0.11),
        ),
      GrassBagFeatureStatusTone.success => (
          t.ok,
          t.ok.withValues(alpha: t.isDark ? 0.20 : 0.11),
        ),
      GrassBagFeatureStatusTone.warning => (
          t.warn,
          t.warn.withValues(alpha: t.isDark ? 0.22 : 0.12),
        ),
      GrassBagFeatureStatusTone.danger => (
          t.err,
          t.err.withValues(alpha: t.isDark ? 0.20 : 0.11),
        ),
      GrassBagFeatureStatusTone.neutral => (
          t.text2,
          t.isDark ? const Color(0x1CFFFFFF) : const Color(0x0D122436),
        ),
    };

    return GrassBagFresnelGlassSurface(
      isPill: true,
      innerWell: true,
      tintColor: bg,
      padding: compact
          ? const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2.5)
          : const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showDot) ...[
            GrassBagStatusDot(
              color: fg,
              size: compact ? 5.5 : 6.0,
              pulsing: pulsing,
            ),
            const SizedBox(width: 5),
          ] else if (icon != null) ...[
            Icon(icon, size: compact ? 10.5 : 11.5, color: fg),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: compact ? 10.5 : 11.0,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.05,
              height: 1.15,
              color: fg,
            ),
          ),
        ],
      ),
    );
  }
}

/// Pure Apple iOS 26 native frameless loading state (Notes / Reminders / Settings):
/// a crisp [CupertinoActivityIndicator] (`radius: 13`) floating directly over the
/// open atmospheric canvas with zero card box, zero pill chrome, and zero
/// redundant text — retaining only an accessible [Semantics] label and automatic
/// [GrassBagMotion.reduceMotion] pause with zero Timer/Ticker leaks.
class GrassBagFeatureSkeletonList extends StatelessWidget {
  const GrassBagFeatureSkeletonList({
    super.key,
    required this.preset,
    this.itemCount = 3,
    this.spacing = 12.0,
    this.animate = true,
  });

  final GrassBagFeatureSkeletonPreset preset;
  final int itemCount;
  final double spacing;
  final bool animate;

  String _semanticLabel() {
    return switch (preset) {
      GrassBagFeatureSkeletonPreset.job => '正在加载后台任务',
      GrassBagFeatureSkeletonPreset.schedule => '正在加载定时任务',
      GrassBagFeatureSkeletonPreset.subagent => '正在加载协作子代理',
      GrassBagFeatureSkeletonPreset.plugin => '正在加载插件列表',
    };
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final spinnerColor = t.text2.withValues(alpha: t.isDark ? 0.86 : 0.72);

    return Semantics(
      label: _semanticLabel(),
      liveRegion: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 28),
        child: Center(
          child: GrassBagActivityIndicator(
            radius: 13.0,
            color: spinnerColor,
            animating: animate,
          ),
        ),
      ),
    );
  }
}

/// Frameless Apple native floating empty-state hero for dedicated feature
/// centers (inspired by iOS 26/27 `ContentUnavailableView` + Liquid Glass).
///
/// Renders directly on the atmospheric silk canvas with ZERO enclosing outer
/// card: a 70dp floating Liquid Glass superellipse icon badge with gentle
/// radial theme glow and 0.5px 135° Fresnel specular rim, crisp 18pt title +
/// concise 13.5pt subtitle (260pt max-width), and restrained floating Liquid
/// Glass capsule actions.
class GrassBagFeatureEmptyCard extends StatelessWidget {
  const GrassBagFeatureEmptyCard({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.accentColor,
    this.scenarioTags = const [],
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
  final Color? accentColor;
  final List<String> scenarioTags;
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
    final highContrast = MediaQuery.highContrastOf(context);
    final accent = accentColor ?? t.primary;
    final hasMain = actionLabel != null && onAction != null;
    final hasSecondary =
        secondaryActionLabel != null && onSecondaryAction != null;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 30),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _FloatingLiquidGlassHeroBadge(
              icon: icon,
              accent: accent,
              tokens: t,
              highContrast: highContrast,
            ),
            const SizedBox(height: 16),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 260),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 18.0,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.36,
                      height: 1.26,
                      color: t.text,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 7),
                    Text(
                      subtitle!,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w400,
                        height: 1.46,
                        letterSpacing: -0.10,
                        color: t.text3,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (hasMain || hasSecondary) ...[
              const SizedBox(height: 22),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                alignment: WrapAlignment.center,
                children: [
                  if (hasMain)
                    primaryAction
                        ? GrassBagPrimaryGlassButton(
                            label: actionLabel!,
                            icon: actionIcon,
                            height: 40,
                            padding: const EdgeInsets.symmetric(horizontal: 18),
                            tier: tier,
                            insideGlass: true,
                            onTap: onAction!,
                          )
                        : _FloatingGlassActionPill(
                            label: actionLabel!,
                            icon: actionIcon,
                            accentForeground: true,
                            highContrast: highContrast,
                            onTap: onAction!,
                          ),
                  if (hasSecondary)
                    _FloatingGlassActionPill(
                      label: secondaryActionLabel!,
                      icon: secondaryActionIcon,
                      accentForeground: false,
                      highContrast: highContrast,
                      onTap: onSecondaryAction!,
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

/// 70dp Apple iOS 26/27 Liquid Glass superellipse hero icon badge floating
/// directly on the page canvas (aligned with the onboarding brand app icon).
class _FloatingLiquidGlassHeroBadge extends StatelessWidget {
  const _FloatingLiquidGlassHeroBadge({
    required this.icon,
    required this.accent,
    required this.tokens,
    required this.highContrast,
  });

  final IconData icon;
  final Color accent;
  final GrassBagTokens tokens;
  final bool highContrast;

  @override
  Widget build(BuildContext context) {
    final t = tokens;
    final isDark = t.isDark;
    const double size = 70.0;
    const double radius = 21.5;

    final auraColor = isDark
        ? t.primaryHi
        : Color.lerp(t.glowTopRight, accent, 0.26)!;
    final glassFill = isDark
        ? Color.lerp(t.cardSolid, accent, 0.22)!.withValues(alpha: 0.58)
        : Colors.white.withValues(alpha: 0.82);
    final glyphColor = isDark
        ? Color.lerp(accent, Colors.white, 0.28)!
        : accent;

    return SizedBox(
      width: 132,
      height: 102,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // Soft ambient radial glow behind the floating superellipse
          Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      auraColor.withValues(alpha: isDark ? 0.28 : 0.28),
                      auraColor.withValues(alpha: isDark ? 0.10 : 0.10),
                      auraColor.withValues(alpha: 0.0),
                    ],
                    stops: const [0.0, 0.52, 1.0],
                  ),
                ),
              ),
            ),
          ),
          // Pure exterior-clipped Liquid Glass floating badge with silky 135° sheen
          SizedBox(
            width: size,
            height: size,
            child: _FloatingFresnelSquircleSurface(
              borderRadius: radius,
              fillColor: glassFill,
              accent: accent,
              isDark: isDark,
              highContrast: highContrast,
              elevated: true,
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  gradient: LinearGradient(
                    begin: const Alignment(-0.85, -0.95),
                    end: const Alignment(0.85, 0.95),
                    colors: isDark
                        ? [
                            Colors.white.withValues(alpha: 0.18),
                            Colors.white.withValues(alpha: 0.04),
                            accent.withValues(alpha: 0.09),
                          ]
                        : [
                            Colors.white.withValues(alpha: 0.94),
                            Colors.white.withValues(alpha: 0.58),
                            auraColor.withValues(alpha: 0.15),
                          ],
                    stops: const [0.0, 0.44, 1.0],
                  ),
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(radius),
                  ),
                ),
                child: Center(
                  child: Icon(icon, size: 30, color: glyphColor),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Crisp floating secondary Liquid Glass capsule button with 0.5px 135°
/// Fresnel specular rim and zero dirty drop shadows.
class _FloatingGlassActionPill extends StatelessWidget {
  const _FloatingGlassActionPill({
    required this.label,
    required this.onTap,
    this.icon,
    this.accentForeground = false,
    required this.highContrast,
  });

  final String label;
  final IconData? icon;
  final VoidCallback onTap;
  final bool accentForeground;
  final bool highContrast;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final fg = accentForeground
        ? (t.isDark ? t.primaryHi : t.primary)
        : t.text;
    final fill = accentForeground
        ? (t.isDark
            ? Color.lerp(Colors.white, t.primary, 0.36)!.withValues(alpha: 0.16)
            : Color.lerp(Colors.white, t.primary, 0.10)!.withValues(alpha: 0.74))
        : (t.isDark
            ? Colors.white.withValues(alpha: 0.09)
            : Colors.white.withValues(alpha: 0.70));

    return Semantics(
      button: true,
      label: label,
      child: GrassBagSpringTap(
        onTap: () {
          GrassBagHaptics.selection();
          onTap();
        },
        pressedScale: 0.96,
        enablePointerGlow: false,
        haptic: false,
        child: _FloatingFresnelPillSurface(
          fillColor: fill,
          accent: t.primaryHi,
          isDark: t.isDark,
          highContrast: highContrast,
          child: SizedBox(
            height: 40,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (icon != null) ...[
                    Icon(icon, size: 14.5, color: fg),
                    const SizedBox(width: 6),
                  ],
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.18,
                      color: fg,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FloatingFresnelSquircleSurface extends StatelessWidget {
  const _FloatingFresnelSquircleSurface({
    required this.borderRadius,
    required this.fillColor,
    required this.accent,
    required this.isDark,
    required this.highContrast,
    this.elevated = false,
    required this.child,
  });

  final double borderRadius;
  final Color fillColor;
  final Color accent;
  final bool isDark;
  final bool highContrast;
  final bool elevated;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final surface = GrassBagFresnelGlassSurface(
      borderRadius: borderRadius,
      elevated: elevated,
      paintTopSheen: true,
      tintColor: fillColor,
      clipBehavior: Clip.antiAlias,
      child: child,
    );
    if (highContrast) return surface;
    final isSolidTier =
        resolveAmbientGlassTier(context) == GrassBagGlassTier.solid;
    if (!isSolidTier) return surface;
    return CustomPaint(
      foregroundPainter: GrassBagFresnelRimPainter(
        isDark: isDark,
        borderRadius: borderRadius,
        accent: accent,
        tinted: true,
        paintTopSheen: true,
        strokeWidth: 0.55,
      ),
      child: surface,
    );
  }
}

class _FloatingFresnelPillSurface extends StatelessWidget {
  const _FloatingFresnelPillSurface({
    required this.fillColor,
    required this.accent,
    required this.isDark,
    required this.highContrast,
    required this.child,
  });

  final Color fillColor;
  final Color accent;
  final bool isDark;
  final bool highContrast;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final surface = GrassBagFresnelGlassSurface(
      isPill: true,
      elevated: false,
      paintTopSheen: true,
      tintColor: fillColor,
      clipBehavior: Clip.antiAlias,
      child: child,
    );
    if (highContrast) return surface;
    final isSolidTier =
        resolveAmbientGlassTier(context) == GrassBagGlassTier.solid;
    if (!isSolidTier) return surface;
    return CustomPaint(
      foregroundPainter: GrassBagFresnelRimPainter(
        isDark: isDark,
        isPill: true,
        accent: accent,
        tinted: true,
        paintTopSheen: true,
        strokeWidth: 0.55,
      ),
      child: surface,
    );
  }
}
