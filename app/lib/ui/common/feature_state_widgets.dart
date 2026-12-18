import 'package:flutter/material.dart';

import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';

/// Skeleton card presets aligned to GrassBag's four feature center layouts.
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
          t.primary.withValues(alpha: t.isDark ? 0.22 : 0.12),
        ),
      GrassBagFeatureStatusTone.success => (
          t.ok,
          t.ok.withValues(alpha: t.isDark ? 0.22 : 0.12),
        ),
      GrassBagFeatureStatusTone.warning => (
          t.warn,
          t.warn.withValues(alpha: t.isDark ? 0.24 : 0.13),
        ),
      GrassBagFeatureStatusTone.danger => (
          t.err,
          t.err.withValues(alpha: t.isDark ? 0.22 : 0.12),
        ),
      GrassBagFeatureStatusTone.neutral => (
          t.text2,
          t.isDark ? const Color(0x20FFFFFF) : t.fill1,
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

/// Staggered Liquid Glass shimmer skeleton list tailored to each feature center
/// (`job`, `schedule`, `subagent`, `plugin`).
///
/// Automatically degrades to a calm static glass placeholder whenever
/// [GrassBagMotion.reduceMotion] (OS Reduce Motion / `disableAnimations`) is active
/// or [animate] is `false`, and guarantees zero lingering Tickers/Timers on dispose.
class GrassBagFeatureSkeletonList extends StatefulWidget {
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

  @override
  State<GrassBagFeatureSkeletonList> createState() =>
      _GrassBagFeatureSkeletonListState();
}

class _GrassBagFeatureSkeletonListState extends State<GrassBagFeatureSkeletonList>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  bool _animating = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1650),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimationState();
  }

  @override
  void didUpdateWidget(covariant GrassBagFeatureSkeletonList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animate != widget.animate) {
      _syncAnimationState();
    }
  }

  void _syncAnimationState() {
    final shouldAnimate = widget.animate && !GrassBagMotion.reduceMotion(context);
    if (shouldAnimate == _animating) return;
    _animating = shouldAnimate;
    if (shouldAnimate) {
      _controller.repeat();
    } else {
      _controller.stop();
      _controller.value = 0.0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final baseColor = t.isDark
        ? Color.lerp(const Color(0x1EFFFFFF), t.primary.withValues(alpha: 0.24), 0.16)!
        : Color.lerp(t.fill2, t.primary.withValues(alpha: 0.14), 0.16)!;
    final subtleColor = t.isDark
        ? Color.lerp(const Color(0x14FFFFFF), t.primary.withValues(alpha: 0.16), 0.14)!
        : Color.lerp(t.fill1, t.primary.withValues(alpha: 0.09), 0.14)!;
    final highlightColor = t.isDark
        ? Color.lerp(const Color(0x32FFFFFF), t.primaryHi.withValues(alpha: 0.30), 0.20)!
        : Color.lerp(const Color(0xB8FFFFFF), t.primarySoft, 0.12)!;

    return Semantics(
      label: '正在加载内容',
      liveRegion: true,
      child: ExcludeSemantics(
        child: AnimatedBuilder(
          animation: _controller,
          builder: (context, _) {
            final rawPhase = _animating ? _controller.value : -1.0;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < widget.itemCount; i++) ...[
                  RepaintBoundary(
                    child: Opacity(
                      opacity: (1.0 - i * 0.065).clamp(0.76, 1.0),
                      child: _SkeletonPresetCard(
                        preset: widget.preset,
                        index: i,
                        phase: rawPhase < 0
                            ? -1.0
                            : ((rawPhase - i * 0.16) % 1.0 + 1.0) % 1.0,
                        baseColor: baseColor,
                        subtleColor: subtleColor,
                        highlightColor: highlightColor,
                        tokens: t,
                      ),
                    ),
                  ),
                  if (i < widget.itemCount - 1) SizedBox(height: widget.spacing),
                ],
              ],
            );
          },
        ),
      ),
    );
  }
}

class _SkeletonPresetCard extends StatelessWidget {
  const _SkeletonPresetCard({
    required this.preset,
    required this.index,
    required this.phase,
    required this.baseColor,
    required this.subtleColor,
    required this.highlightColor,
    required this.tokens,
  });

  final GrassBagFeatureSkeletonPreset preset;
  final int index;
  final double phase;
  final Color baseColor;
  final Color subtleColor;
  final Color highlightColor;
  final GrassBagTokens tokens;

  Widget _bar({
    double? width,
    double widthFactor = 1.0,
    required double height,
    double? radius,
    bool isPill = false,
    bool subtle = false,
    Color? tint,
  }) {
    final fill = tint ?? (subtle ? subtleColor : baseColor);
    final shape = isPill
        ? const StadiumBorder()
        : RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(radius ?? (height * 0.48)),
          );
    final Decoration decoration;
    if (phase < 0) {
      decoration = ShapeDecoration(color: fill, shape: shape);
    } else {
      final center = -1.35 + phase * 3.7;
      decoration = ShapeDecoration(
        shape: shape,
        gradient: LinearGradient(
          begin: Alignment(center - 0.85, -0.25),
          end: Alignment(center + 0.85, 0.25),
          colors: [fill, highlightColor, fill],
          stops: const [0.0, 0.5, 1.0],
        ),
      );
    }
    final box = DecoratedBox(
      decoration: decoration,
      child: SizedBox(width: width, height: height),
    );
    if (width != null) return box;
    return FractionallySizedBox(
      alignment: Alignment.centerLeft,
      widthFactor: widthFactor,
      child: box,
    );
  }

  @override
  Widget build(BuildContext context) {
    final pillTint = tokens.primary.withValues(alpha: tokens.isDark ? 0.20 : 0.11);
    return switch (preset) {
      GrassBagFeatureSkeletonPreset.job => GrassBagCard(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  _bar(width: 34, height: 34, radius: 10.5, tint: pillTint),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _bar(
                          height: 13.5,
                          widthFactor: const [0.76, 0.62, 0.68][index % 3],
                        ),
                        const SizedBox(height: 6),
                        _bar(
                          height: 10,
                          widthFactor: const [0.50, 0.42, 0.54][index % 3],
                          subtle: true,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  _bar(width: 50, height: 22, isPill: true, tint: pillTint),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  _bar(width: 96, height: 26, isPill: true, subtle: true),
                  const SizedBox(width: 7),
                  _bar(width: 72, height: 26, isPill: true, subtle: true),
                ],
              ),
            ],
          ),
        ),
      GrassBagFeatureSkeletonPreset.schedule => GrassBagCard(
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  _bar(width: 36, height: 36, radius: 11, tint: pillTint),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _bar(
                          height: 14,
                          widthFactor: const [0.68, 0.54, 0.72][index % 3],
                        ),
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            _bar(
                              width: const [74.0, 62.0, 82.0][index % 3],
                              height: 10,
                              subtle: true,
                            ),
                            const SizedBox(width: 6),
                            _bar(width: 62, height: 17, isPill: true, subtle: true),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  _bar(width: 44, height: 24, isPill: true, tint: pillTint),
                ],
              ),
              const SizedBox(height: 11),
              GrassBagFresnelGlassSurface(
                borderRadius: 12,
                innerWell: true,
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9.5),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _bar(height: 10.5, widthFactor: 0.90, subtle: true),
                    const SizedBox(height: 6),
                    _bar(
                      height: 10.5,
                      widthFactor: const [0.60, 0.48, 0.56][index % 3],
                      subtle: true,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 11),
              Row(
                children: [
                  _bar(width: 7, height: 7, isPill: true, tint: pillTint),
                  const SizedBox(width: 6),
                  _bar(width: 108, height: 10, subtle: true),
                  const Spacer(),
                  _bar(width: 74, height: 26, isPill: true, tint: pillTint),
                ],
              ),
            ],
          ),
        ),
      GrassBagFeatureSkeletonPreset.subagent => GrassBagCard(
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  _bar(width: 36, height: 36, radius: 11, tint: pillTint),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: _bar(
                                width: const [114.0, 92.0, 128.0][index % 3],
                                height: 14,
                              ),
                            ),
                            const SizedBox(width: 7),
                            _bar(width: 50, height: 20, isPill: true, tint: pillTint),
                          ],
                        ),
                        const SizedBox(height: 6),
                        _bar(
                          height: 10,
                          widthFactor: const [0.58, 0.48, 0.64][index % 3],
                          subtle: true,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 11),
              _bar(height: 11.5, widthFactor: 0.88, subtle: true),
              const SizedBox(height: 6),
              _bar(
                height: 11.5,
                widthFactor: const [0.62, 0.50, 0.70][index % 3],
                subtle: true,
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  _bar(width: 78, height: 26, isPill: true, tint: pillTint),
                  const SizedBox(width: 8),
                  _bar(width: 74, height: 26, isPill: true, subtle: true),
                ],
              ),
            ],
          ),
        ),
      GrassBagFeatureSkeletonPreset.plugin => GrassBagCard(
          borderRadius: 20,
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _bar(width: 40, height: 40, radius: 12, tint: pillTint),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: _bar(
                                width: const [120.0, 96.0, 134.0][index % 3],
                                height: 14,
                              ),
                            ),
                            const SizedBox(width: 6),
                            _bar(width: 36, height: 18, isPill: true, tint: pillTint),
                          ],
                        ),
                        const SizedBox(height: 6),
                        _bar(
                          height: 10,
                          widthFactor: const [0.62, 0.50, 0.68][index % 3],
                          subtle: true,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 10),
                  _bar(width: 48, height: 28, isPill: true, tint: pillTint),
                ],
              ),
              const SizedBox(height: 10),
              _bar(height: 11, widthFactor: 0.92, subtle: true),
              const SizedBox(height: 6),
              _bar(
                height: 11,
                widthFactor: const [0.58, 0.68, 0.50][index % 3],
                subtle: true,
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  _bar(width: 48, height: 19, isPill: true, tint: pillTint),
                  const SizedBox(width: 6),
                  _bar(width: 58, height: 19, isPill: true, subtle: true),
                ],
              ),
            ],
          ),
        ),
    };
  }
}

/// Upgraded Liquid Glass empty-state card for dedicated feature center pages.
///
/// Features a dual-layer luminous frosted icon pedestal (radial accent aura +
/// 52px superellipse frosted glass tray), 280px max-width refined typography,
/// optional 2–3 scenario micro-pill tags, and restrained primary/secondary
/// Liquid Glass actions.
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
    final accent = accentColor ?? t.primary;
    final hasMain = actionLabel != null && onAction != null;
    final hasSecondary = secondaryActionLabel != null && onSecondaryAction != null;
    final visibleTags = scenarioTags
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .take(3)
        .toList(growable: false);

    return GrassBagCard(
      borderRadius: 26,
      padding: const EdgeInsets.fromLTRB(22, 26, 22, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _DualLayerGlassIconPedestal(
            icon: icon,
            accent: accent,
            isDark: t.isDark,
          ),
          const SizedBox(height: 12),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 280),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.26,
                    height: 1.3,
                    color: t.text,
                  ),
                ),
                if (subtitle != null && subtitle!.isNotEmpty) ...[
                  const SizedBox(height: 6),
                  Text(
                    subtitle!,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12.8,
                      height: 1.48,
                      letterSpacing: -0.08,
                      color: t.text3,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (visibleTags.isNotEmpty) ...[
            const SizedBox(height: 14),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              alignment: WrapAlignment.center,
              children: [
                for (final tag in visibleTags)
                  GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    tintColor: accent.withValues(alpha: t.isDark ? 0.13 : 0.075),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 4.5,
                          height: 4.5,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: accent.withValues(alpha: t.isDark ? 0.90 : 0.72),
                          ),
                        ),
                        const SizedBox(width: 5.5),
                        Text(
                          tag,
                          style: TextStyle(
                            fontSize: 11.2,
                            fontWeight: FontWeight.w500,
                            letterSpacing: -0.05,
                            color: t.text2,
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
          if (hasMain || hasSecondary) ...[
            const SizedBox(height: 18),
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
                          height: 38,
                          tier: tier,
                          insideGlass: true,
                          onTap: onAction!,
                        )
                      : GrassBagSecondaryGlassButton(
                          label: actionLabel!,
                          icon: actionIcon,
                          height: 38,
                          tier: tier,
                          insideGlass: true,
                          accentForeground: true,
                          onTap: onAction!,
                        ),
                if (hasSecondary)
                  GrassBagSecondaryGlassButton(
                    label: secondaryActionLabel!,
                    icon: secondaryActionIcon,
                    height: 38,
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

class _DualLayerGlassIconPedestal extends StatelessWidget {
  const _DualLayerGlassIconPedestal({
    required this.icon,
    required this.accent,
    required this.isDark,
  });

  final IconData icon;
  final Color accent;
  final bool isDark;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 96,
      height: 82,
      child: Stack(
        alignment: Alignment.center,
        children: [
          // Layer 1: Soft radial ambient glow in accent hue
          Container(
            width: 96,
            height: 82,
            decoration: BoxDecoration(
              gradient: RadialGradient(
                radius: 0.56,
                colors: [
                  accent.withValues(alpha: isDark ? 0.34 : 0.22),
                  accent.withValues(alpha: isDark ? 0.12 : 0.08),
                  accent.withValues(alpha: 0.0),
                ],
                stops: const [0.0, 0.54, 1.0],
              ),
            ),
          ),
          // Layer 2: Concentric translucent outer halo tray
          Container(
            width: 66,
            height: 66,
            decoration: ShapeDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: isDark
                    ? [
                        Colors.white.withValues(alpha: 0.10),
                        accent.withValues(alpha: 0.07),
                      ]
                    : [
                        Colors.white.withValues(alpha: 0.80),
                        accent.withValues(alpha: 0.06),
                      ],
              ),
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(21),
                side: BorderSide(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.12)
                      : accent.withValues(alpha: 0.16),
                  width: 0.75,
                ),
              ),
            ),
          ),
          // Layer 3: 52px continuous superellipse frosted icon pedestal
          Container(
            width: 52,
            height: 52,
            decoration: ShapeDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: isDark
                    ? [
                        Color.lerp(accent, Colors.white, 0.22)!.withValues(alpha: 0.34),
                        accent.withValues(alpha: 0.16),
                      ]
                    : [
                        Colors.white.withValues(alpha: 0.94),
                        accent.withValues(alpha: 0.14),
                      ],
              ),
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(16.5),
                side: BorderSide(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.24)
                      : Colors.white.withValues(alpha: 0.95),
                  width: 0.9,
                ),
              ),
              shadows: [
                BoxShadow(
                  color: accent.withValues(alpha: isDark ? 0.28 : 0.16),
                  blurRadius: 14,
                  offset: const Offset(0, 5),
                ),
                BoxShadow(
                  color: Colors.black.withValues(alpha: isDark ? 0.24 : 0.06),
                  blurRadius: 8,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            child: Icon(
              icon,
              size: 24,
              color: isDark ? Color.lerp(accent, Colors.white, 0.28) : accent,
            ),
          ),
        ],
      ),
    );
  }
}
