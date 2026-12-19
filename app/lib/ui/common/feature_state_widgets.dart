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
/// radial theme glow and calm Fresnel rim, crisp 18pt title +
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
    final ambientTier = resolveAmbientGlassTier(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final effectiveTier = (highContrast ||
            tier == GrassBagGlassTier.solid ||
            ambientTier == GrassBagGlassTier.solid)
        ? GrassBagGlassTier.solid
        : (tier == GrassBagGlassTier.frosted ||
                ambientTier == GrassBagGlassTier.frosted)
            ? GrassBagGlassTier.frosted
            : GrassBagGlassTier.liquid;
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
              tier: effectiveTier,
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
                            tier: effectiveTier,
                            insideGlass: true,
                            onTap: onAction!,
                          )
                        : _FloatingGlassActionPill(
                            label: actionLabel!,
                            icon: actionIcon,
                            accentForeground: true,
                            tier: effectiveTier,
                            highContrast: highContrast,
                            onTap: onAction!,
                          ),
                  if (hasSecondary)
                    _FloatingGlassActionPill(
                      label: secondaryActionLabel!,
                      icon: secondaryActionIcon,
                      accentForeground: false,
                      tier: effectiveTier,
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
    required this.tier,
    required this.highContrast,
  });

  final IconData icon;
  final Color accent;
  final GrassBagTokens tokens;
  final GrassBagGlassTier tier;
  final bool highContrast;

  @override
  Widget build(BuildContext context) {
    final t = tokens;
    final isDark = t.isDark;
    final isSolid = highContrast || tier == GrassBagGlassTier.solid;
    final isFrosted = !isSolid && tier == GrassBagGlassTier.frosted;
    const double size = 70.0;
    const double radius = 21.5;

    // Pure neutral clear white glass in liquid/frosted (zero primary/accent dirty tint);
    // crisp t.cardSolid in solid & highContrast tiers.
    final Color glassFill = isSolid
        ? t.cardSolid
        : (isDark
            ? Colors.white.withValues(alpha: isFrosted ? 0.125 : 0.082)
            : Colors.white.withValues(alpha: isFrosted ? 0.84 : 0.66));
    final glyphColor = isDark
        ? (highContrast ? Colors.white : Color.lerp(accent, Colors.white, 0.28)!)
        : accent;
    final auraPeak = isDark
        ? (isFrosted ? 0.08 : 0.11)
        : (isFrosted ? 0.34 : 0.44);

    return SizedBox(
      width: 132,
      height: 102,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // Soft neutral ambient radial glow behind the floating superellipse
          // (disabled in solid & high-contrast modes).
          if (!isSolid)
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: RadialGradient(
                      colors: [
                        Colors.white.withValues(alpha: auraPeak),
                        Colors.white.withValues(alpha: auraPeak * 0.32),
                        Colors.white.withValues(alpha: 0.0),
                      ],
                      stops: const [0.0, 0.52, 1.0],
                    ),
                  ),
                ),
              ),
            ),
          // Pure exterior-clipped Liquid Glass floating badge on a uniform clear base
          SizedBox(
            width: size,
            height: size,
            child: _FloatingFresnelSquircleSurface(
              borderRadius: radius,
              fillColor: glassFill,
              accent: accent,
              isDark: isDark,
              tier: tier,
              highContrast: highContrast,
              elevated: false,
              child: Center(
                child: Icon(icon, size: 30, color: glyphColor),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Crisp floating secondary Liquid Glass capsule button with a calm Fresnel rim
/// and zero dirty drop shadows.
class _FloatingGlassActionPill extends StatelessWidget {
  const _FloatingGlassActionPill({
    required this.label,
    required this.onTap,
    this.icon,
    this.accentForeground = false,
    required this.tier,
    required this.highContrast,
  });

  final String label;
  final IconData? icon;
  final VoidCallback onTap;
  final bool accentForeground;
  final GrassBagGlassTier tier;
  final bool highContrast;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final isSolid = highContrast || tier == GrassBagGlassTier.solid;
    final isFrosted = !isSolid && tier == GrassBagGlassTier.frosted;
    final fg = accentForeground
        ? (t.isDark ? (highContrast ? Colors.white : t.primaryHi) : t.primary)
        : t.text;
    // Pure neutral clear white glass in liquid/frosted (zero t.primary dirty tint);
    // solid opaque t.cardSolid in solid & high-contrast modes.
    final Color fill = isSolid
        ? t.cardSolid
        : (t.isDark
            ? Colors.white.withValues(
                alpha: isFrosted
                    ? (accentForeground ? 0.145 : 0.125)
                    : (accentForeground ? 0.105 : 0.085),
              )
            : Colors.white.withValues(
                alpha: isFrosted
                    ? (accentForeground ? 0.88 : 0.84)
                    : (accentForeground ? 0.72 : 0.66),
              ));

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
          tier: tier,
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
    required this.tier,
    required this.highContrast,
    this.elevated = false,
    required this.child,
  });

  final double borderRadius;
  final Color fillColor;
  final Color accent;
  final bool isDark;
  final GrassBagGlassTier tier;
  final bool highContrast;
  final bool elevated;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final effectiveTier =
        highContrast ? GrassBagGlassTier.solid : tier;
    final isSolid = effectiveTier == GrassBagGlassTier.solid;
    return GrassBagGlassTierScope(
      tier: effectiveTier,
      child: GrassBagFresnelGlassSurface(
        borderRadius: borderRadius,
        elevated: isSolid ? false : elevated,
        paintTopSheen: false,
        tintColor: fillColor,
        clipBehavior: Clip.antiAlias,
        child: child,
      ),
    );
  }
}

class _FloatingFresnelPillSurface extends StatelessWidget {
  const _FloatingFresnelPillSurface({
    required this.fillColor,
    required this.accent,
    required this.isDark,
    required this.tier,
    required this.highContrast,
    required this.child,
  });

  final Color fillColor;
  final Color accent;
  final bool isDark;
  final GrassBagGlassTier tier;
  final bool highContrast;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final effectiveTier =
        highContrast ? GrassBagGlassTier.solid : tier;
    return GrassBagGlassTierScope(
      tier: effectiveTier,
      child: GrassBagFresnelGlassSurface(
        isPill: true,
        elevated: false,
        paintTopSheen: false,
        tintColor: fillColor,
        clipBehavior: Clip.antiAlias,
        child: child,
      ),
    );
  }
}
