import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../theme/grassbag_glass.dart';
import '../theme/grassbag_ios27_primitives.dart';
import '../theme/grassbag_theme.dart';
import 'mini_app_theme.dart';
import 'scripting_navigation_shell.dart';

// =============================================================================
// 1. <EmptyState> — Frameless iOS 27 Floating Empty State
// =============================================================================

/// Frameless Apple iOS 27 empty state for Scripting Mini-Apps (`<EmptyState>` /
/// `<ContentUnavailableView>`).
///
/// Directly delegates to [GrassBagFramelessEmptyState] and
/// [GrassBagFrostedIconBadge] (`70dp` soft superellipse badge floating on the
/// open canvas with zero enclosing outer card).
class ScriptingEmptyState extends StatelessWidget {
  const ScriptingEmptyState({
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
    this.tier = GrassBagGlassTier.liquid,
    this.padding = const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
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
  final GrassBagGlassTier tier;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return GrassBagFramelessEmptyState(
      key: const ValueKey('scripting-empty-state'),
      icon: icon,
      title: title,
      subtitle: subtitle,
      accentColor: accentColor,
      actionLabel: actionLabel,
      actionIcon: actionIcon,
      onAction: onAction,
      primaryAction: primaryAction,
      secondaryActionLabel: secondaryActionLabel,
      secondaryActionIcon: secondaryActionIcon,
      onSecondaryAction: onSecondaryAction,
      tier: tier,
      padding: padding,
    );
  }
}

// =============================================================================
// 2. <AnimatedNumber> — Tabular-Figure Spring Rolling Metric
// =============================================================================

/// Smoothly rolling numeric readout with `FontFeature.tabularFigures()` so
/// digits never jitter horizontally while animating.
///
/// Respects `reduceMotion` from both [MiniAppThemeScope] and system
/// [MediaQuery.disableAnimationsOf] by jumping directly to [value].
class ScriptingAnimatedNumber extends StatefulWidget {
  const ScriptingAnimatedNumber({
    super.key,
    required this.value,
    this.prefix = '',
    this.suffix = '',
    this.decimals,
    this.durationMs = 520,
    this.fontSize = 28.0,
    this.fontWeight = FontWeight.w700,
    this.color,
    this.letterSpacing,
    this.grouping = false,
    this.textAlign = TextAlign.start,
  });

  final double value;
  final String prefix;
  final String suffix;
  final int? decimals;
  final int durationMs;
  final double fontSize;
  final FontWeight fontWeight;
  final Color? color;
  final double? letterSpacing;
  final bool grouping;
  final TextAlign textAlign;

  /// Formats [number] cleanly with fixed decimal precision and optional
  /// thousands grouping separators.
  static String formatValue(
    double number, {
    int? decimals,
    bool grouping = false,
  }) {
    final safe = number.isFinite ? number : 0.0;
    final effectiveDecimals = decimals != null
        ? decimals.clamp(0, 6)
        : (safe == safe.truncateToDouble()
            ? 0
            : ((safe * 10).roundToDouble() == safe * 10 ? 1 : 2));
    final fixed = safe.toStringAsFixed(effectiveDecimals);
    if (!grouping) return fixed;

    final isNeg = fixed.startsWith('-');
    final unsigned = isNeg ? fixed.substring(1) : fixed;
    final dotIdx = unsigned.indexOf('.');
    final intPart = dotIdx >= 0 ? unsigned.substring(0, dotIdx) : unsigned;
    final fracPart = dotIdx >= 0 ? unsigned.substring(dotIdx) : '';

    final buf = StringBuffer();
    if (isNeg) buf.write('-');
    for (var i = 0; i < intPart.length; i++) {
      final remaining = intPart.length - i;
      if (i > 0 && remaining % 3 == 0) buf.write(',');
      buf.write(intPart[i]);
    }
    buf.write(fracPart);
    return buf.toString();
  }

  @override
  State<ScriptingAnimatedNumber> createState() =>
      _ScriptingAnimatedNumberState();
}

class _ScriptingAnimatedNumberState extends State<ScriptingAnimatedNumber>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late Animation<double> _animation;
  late double _displayedValue;

  double get _safeTarget => widget.value.isFinite ? widget.value : 0.0;

  Duration get _effectiveDuration {
    final ms = widget.durationMs.clamp(0, 3000);
    return Duration(milliseconds: ms);
  }

  @override
  void initState() {
    super.initState();
    _displayedValue = _safeTarget;
    _controller = AnimationController(
      vsync: this,
      duration: _effectiveDuration,
    );
    _animation = AlwaysStoppedAnimation<double>(_displayedValue);
  }

  @override
  void didUpdateWidget(covariant ScriptingAnimatedNumber oldWidget) {
    super.didUpdateWidget(oldWidget);
    final target = _safeTarget;
    final style = GrassBagIos27Style.of(context);
    if (oldWidget.durationMs != widget.durationMs) {
      _controller.duration = _effectiveDuration;
    }
    if ((target - _displayedValue).abs() < 1e-9) return;

    if (style.reduceMotion || widget.durationMs <= 0) {
      _controller.stop();
      _displayedValue = target;
      _animation = AlwaysStoppedAnimation<double>(target);
      return;
    }

    final begin = _animation.value;
    _animation = Tween<double>(begin: begin, end: target).animate(
      CurvedAnimation(parent: _controller, curve: Curves.easeOutCubic),
    );
    _controller
      ..reset()
      ..forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final clampedSize = widget.fontSize.clamp(10.0, 96.0).toDouble();
    final tracking =
        widget.letterSpacing ?? (clampedSize >= 24.0 ? -0.6 : -0.2);

    return AnimatedBuilder(
      animation: _controller,
      builder: (ctx, _) {
        final current = style.reduceMotion ? _safeTarget : _animation.value;
        _displayedValue = current;
        final formatted = ScriptingAnimatedNumber.formatValue(
          current,
          decimals: widget.decimals,
          grouping: widget.grouping,
        );
        final text = '${widget.prefix}$formatted${widget.suffix}';
        final numberColor = widget.color ?? style.text;
        final unitSize = (clampedSize * 0.54).clamp(11.5, 20.0).toDouble();
        final unitColor = (widget.color ?? style.textSecondary).withValues(
          alpha: style.isDark ? 0.78 : 0.72,
        );
        final numberStyle = style.textStyle(
          fontSize: clampedSize,
          fontWeight: widget.fontWeight,
          letterSpacing: tracking,
          height: 1.10,
          color: numberColor,
          fontFeatures: const [ui.FontFeature.tabularFigures()],
        );
        final hasAffix =
            widget.prefix.isNotEmpty || widget.suffix.isNotEmpty;
        return Semantics(
          liveRegion: true,
          value: text,
          child: hasAffix
              ? Text.rich(
                  TextSpan(
                    children: [
                      if (widget.prefix.isNotEmpty)
                        TextSpan(
                          text: widget.prefix,
                          style: style.textStyle(
                            fontSize: unitSize,
                            fontWeight: FontWeight.w600,
                            letterSpacing: -0.1,
                            color: unitColor,
                          ),
                        ),
                      TextSpan(text: formatted, style: numberStyle),
                      if (widget.suffix.isNotEmpty)
                        TextSpan(
                          text: widget.suffix,
                          style: style.textStyle(
                            fontSize: unitSize,
                            fontWeight: FontWeight.w500,
                            letterSpacing: -0.1,
                            color: unitColor,
                          ),
                        ),
                    ],
                  ),
                  key: const ValueKey('scripting-animated-number-text'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: widget.textAlign,
                )
              : Text(
                  formatted,
                  key: const ValueKey('scripting-animated-number-text'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: widget.textAlign,
                  style: numberStyle,
                ),
        );
      },
    );
  }
}

// =============================================================================
// 3. <ReorderableList> / <ReorderableForEach> — Drag-and-Drop Reorder List
// =============================================================================

/// An individual row item passed to [ScriptingReorderableList].
@immutable
class ScriptingReorderableItem {
  const ScriptingReorderableItem({
    required this.itemKey,
    required this.child,
  });

  final String itemKey;
  final Widget child;
}

/// Interactive drag-and-drop reorderable list for Scripting Mini-Apps
/// (`<ReorderableList>` and `<ReorderableForEach>`).
///
/// Supports both immediate drag handles and long-press drag, normalizes
/// Flutter's post-removal `newIndex` into intuitive destination indices,
/// and renders a light, airy lifted surface while dragging.
class ScriptingReorderableList extends StatelessWidget {
  const ScriptingReorderableList({
    super.key,
    required this.items,
    required this.onReorder,
    this.showDragHandle = true,
    this.spacing = 0.0,
    this.shrinkWrap = true,
    this.surfaceItems = true,
    this.dividerIndent = 16.0,
    this.itemPadding = const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
  });

  final List<ScriptingReorderableItem> items;
  final void Function(int oldIndex, int newIndex)? onReorder;
  final bool showDragHandle;
  final double spacing;
  final bool shrinkWrap;
  final bool surfaceItems;
  final double dividerIndent;
  final EdgeInsetsGeometry itemPadding;

  /// Normalizes Flutter's [ReorderableListView] `(oldIndex, rawNewIndex)` pair
  /// into a safe `(fromIndex, toIndex)` pair suitable for JS array splicing:
  /// `const [moved] = arr.splice(fromIndex, 1); arr.splice(toIndex, 0, moved);`.
  static ({int oldIndex, int newIndex})? normalizeReorderIndex(
    int oldIndex,
    int rawNewIndex,
    int itemCount,
  ) {
    if (itemCount <= 1) return null;
    if (oldIndex < 0 || oldIndex >= itemCount) return null;
    var adjusted = rawNewIndex;
    if (adjusted > oldIndex) {
      adjusted -= 1;
    }
    adjusted = adjusted.clamp(0, itemCount - 1);
    if (adjusted == oldIndex) return null;
    return (oldIndex: oldIndex, newIndex: adjusted);
  }

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final style = GrassBagIos27Style.of(context);
    final gap = surfaceItems ? 0.0 : spacing.clamp(0.0, 28.0).toDouble();
    final cardRadius = style.scaleRadius(20.0);
    final liftRadius = style.scaleRadius(16.0);
    final hairlineColor = style.isDark
        ? Colors.white.withValues(alpha: 0.085)
        : Colors.black.withValues(alpha: 0.065);

    final listWidget = ReorderableListView.builder(
      key: const ValueKey('scripting-reorderable-list'),
      shrinkWrap: shrinkWrap,
      physics: shrinkWrap
          ? const NeverScrollableScrollPhysics()
          : const BouncingScrollPhysics(
              parent: AlwaysScrollableScrollPhysics(),
            ),
      buildDefaultDragHandles: false,
      itemCount: items.length,
      onReorder: (oldIndex, rawNewIndex) {
        final normalized =
            normalizeReorderIndex(oldIndex, rawNewIndex, items.length);
        if (normalized == null) return;
        GrassBagHaptics.selection();
        onReorder?.call(normalized.oldIndex, normalized.newIndex);
      },
      proxyDecorator: (child, index, animation) {
        return AnimatedBuilder(
          animation: animation,
          builder: (ctx, inner) {
            final t = style.reduceMotion
                ? 1.0
                : Curves.easeOutCubic.transform(animation.value);
            final scale = style.reduceMotion ? 1.0 : ui.lerpDouble(1.0, 1.02, t)!;
            final shadowAlpha = (style.isDark ? 0.30 : 0.11) * t;
            return Transform.scale(
              scale: scale,
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  color: surfaceItems
                      ? style.surfaceSolid.withValues(alpha: 0.94 * t)
                      : Colors.transparent,
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(liftRadius),
                  ),
                  shadows: style.highContrast
                      ? null
                      : [
                          BoxShadow(
                            color: Colors.black.withValues(alpha: shadowAlpha),
                            blurRadius: 22.0 * t,
                            offset: Offset(0, 8.0 * t),
                          ),
                        ],
                ),
                child: Material(
                  type: MaterialType.transparency,
                  child: inner,
                ),
              ),
            );
          },
          child: child,
        );
      },
      itemBuilder: (ctx, index) {
        final item = items[index];
        final isLast = index == items.length - 1;
        final rowInner = Padding(
          padding: itemPadding,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(child: item.child),
              if (showDragHandle) ...[
                const SizedBox(width: 10),
                ReorderableDragStartListener(
                  index: index,
                  child: Semantics(
                    label: '拖拽排序',
                    button: true,
                    child: MouseRegion(
                      cursor: SystemMouseCursors.grab,
                      child: SizedBox(
                        key: ValueKey('scripting-reorder-handle-$index'),
                        width: 28,
                        height: 32,
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: Icon(
                            CupertinoIcons.line_horizontal_3,
                            size: 17,
                            color: style.textMuted.withValues(
                              alpha: style.isDark ? 0.56 : 0.44,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        );

        final rowBody = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            rowInner,
            if (surfaceItems && !isLast)
              Divider(
                height: 0.5,
                thickness: 0.5,
                indent: dividerIndent.clamp(0.0, 96.0).toDouble(),
                endIndent: 16.0,
                color: hairlineColor,
              ),
          ],
        );

        return Padding(
          key: ValueKey<String>('reorder-item-${item.itemKey}-$index'),
          padding: EdgeInsets.only(bottom: isLast ? 0 : gap),
          child: ReorderableDelayedDragStartListener(
            index: index,
            child: rowBody,
          ),
        );
      },
    );

    if (!surfaceItems) return listWidget;
    return GrassBagNeutralGlassCard(
      borderRadius: cardRadius,
      child: listWidget,
    );
  }
}

// =============================================================================
// 4. <FloatingActionBar> — Bottom Floating Liquid Glass Action Capsule
// =============================================================================

/// Compact secondary/icon action descriptor for [ScriptingFloatingActionBar].
@immutable
class ScriptingFloatingBarAction {
  const ScriptingFloatingBarAction({
    this.label,
    this.icon,
    this.onTap,
    this.destructive = false,
    this.enabled = true,
  });

  final String? label;
  final IconData? icon;
  final VoidCallback? onTap;
  final bool destructive;
  final bool enabled;
}

/// Bottom-floating Apple iOS 27 Liquid Glass capsule action bar
/// (`<FloatingActionBar>`).
///
/// Renders authentic [BackdropFilter] optical translucency with zero thick
/// white borders or plastic framing, degrading cleanly across `editorial`,
/// `minimalFlat`, `solidNative`, `highContrast`, and `reduceTransparency`.
class ScriptingFloatingActionBar extends StatelessWidget {
  const ScriptingFloatingActionBar({
    super.key,
    this.primaryLabel,
    this.primaryIcon,
    this.onPrimary,
    this.primaryLoading = false,
    this.primaryDisabled = false,
    this.secondaryLabel,
    this.secondaryIcon,
    this.onSecondary,
    this.leadingText,
    this.actions = const <ScriptingFloatingBarAction>[],
    this.children = const <Widget>[],
    this.tier = GrassBagGlassTier.liquid,
    this.respectSafeArea = false,
  });

  final String? primaryLabel;
  final IconData? primaryIcon;
  final VoidCallback? onPrimary;
  final bool primaryLoading;
  final bool primaryDisabled;
  final String? secondaryLabel;
  final IconData? secondaryIcon;
  final VoidCallback? onSecondary;
  final String? leadingText;
  final List<ScriptingFloatingBarAction> actions;
  final List<Widget> children;
  final GrassBagGlassTier tier;
  final bool respectSafeArea;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final theme = resolveMiniAppShellTheme(context, tier: tier);
    final hasPrimary = primaryLabel != null && primaryLabel!.trim().isNotEmpty;
    final hasSecondary =
        secondaryLabel != null && secondaryLabel!.trim().isNotEmpty;
    final hasLeading = leadingText != null && leadingText!.trim().isNotEmpty;

    final rowChildren = <Widget>[];

    if (hasLeading) {
      rowChildren.add(
        Flexible(
          child: Padding(
            padding: const EdgeInsets.only(left: 6, right: 8),
            child: Text(
              leadingText!.trim(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style.textStyle(
                fontSize: 13.0,
                fontWeight: FontWeight.w500,
                color: style.textSecondary,
              ),
            ),
          ),
        ),
      );
    }

    for (var i = 0; i < actions.length; i++) {
      final act = actions[i];
      if (act.label != null && act.label!.trim().isNotEmpty) {
        rowChildren.add(
          GrassBagIos27ActionButton(
            label: act.label!.trim(),
            icon: act.icon,
            height: 36.0,
            padding: const EdgeInsets.symmetric(horizontal: 13),
            variant: act.destructive
                ? GrassBagIos27ButtonStyle.destructive
                : GrassBagIos27ButtonStyle.secondary,
            enabled: act.enabled,
            onTap: act.onTap,
          ),
        );
      } else if (act.icon != null) {
        rowChildren.add(
          _FloatingCapsuleIconAction(
            icon: act.icon!,
            destructive: act.destructive,
            enabled: act.enabled,
            onTap: act.onTap,
          ),
        );
      }
      if (i < actions.length - 1 || hasSecondary || hasPrimary) {
        rowChildren.add(const SizedBox(width: 8));
      }
    }

    if (children.isNotEmpty) {
      for (var i = 0; i < children.length; i++) {
        rowChildren.add(Flexible(child: children[i]));
        if (i < children.length - 1 || hasSecondary || hasPrimary) {
          rowChildren.add(const SizedBox(width: 8));
        }
      }
    }

    final usesGlass = miniAppShellUsesBackdropGlass(theme, tier: tier);
    if (hasSecondary) {
      if (usesGlass && hasLeading && actions.isEmpty && children.isEmpty) {
        rowChildren.add(
          Container(
            width: 0.5,
            height: 16,
            margin: const EdgeInsets.only(right: 2),
            color: style.isDark
                ? Colors.white.withValues(alpha: 0.18)
                : Colors.black.withValues(alpha: 0.12),
          ),
        );
      }
      rowChildren.add(
        usesGlass
            ? _FloatingGlassSecondaryPill(
                label: secondaryLabel!.trim(),
                icon: secondaryIcon,
                onTap: onSecondary,
              )
            : GrassBagIos27ActionButton(
                label: secondaryLabel!.trim(),
                icon: secondaryIcon,
                height: 38.0,
                padding: const EdgeInsets.symmetric(horizontal: 15),
                variant: GrassBagIos27ButtonStyle.secondary,
                onTap: onSecondary,
              ),
      );
      if (hasPrimary) rowChildren.add(const SizedBox(width: 6));
    }

    if (hasPrimary) {
      rowChildren.add(
        GrassBagIos27ActionButton(
          label: primaryLabel!.trim(),
          icon: primaryIcon,
          height: 38.0,
          padding: const EdgeInsets.symmetric(horizontal: 18),
          variant: GrassBagIos27ButtonStyle.primary,
          loading: primaryLoading,
          enabled: !primaryDisabled,
          onTap: onPrimary,
        ),
      );
    }

    if (rowChildren.isEmpty) return const SizedBox.shrink();

    final isCapsule = usesGlass || style.controlRadius() >= 900.0;
    final resolvedRadius = isCapsule ? 999.0 : style.scaleRadius(16.0);

    Widget bar = _ScriptingRealLiquidGlassSurface(
      key: const ValueKey('scripting-floating-action-bar'),
      theme: theme,
      tier: tier,
      isPill: isCapsule,
      borderRadius: resolvedRadius,
      elevated: false,
      clearGlass: false,
      interactiveGlow: true,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: rowChildren,
      ),
    );

    if (respectSafeArea) {
      final bottomInset = MediaQuery.paddingOf(context).bottom;
      bar = Padding(
        padding: EdgeInsets.fromLTRB(16, 0, 16, math.max(12.0, bottomInset + 8.0)),
        child: bar,
      );
    }

    return Center(child: bar);
  }
}

class _FloatingCapsuleIconAction extends StatelessWidget {
  const _FloatingCapsuleIconAction({
    required this.icon,
    required this.destructive,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final bool destructive;
  final bool enabled;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final active = enabled && onTap != null;
    final fg = destructive
        ? (style.isDark
            ? Color.lerp(style.error, Colors.white, 0.14)!
            : style.error)
        : style.text;
    final bg = destructive
        ? style.errorSoft
        : (style.surfaceStyle == MiniAppSurfaceStyle.outlined
            ? style.surfaceSolid
            : style.surfaceSecondary.withValues(
                alpha: style.isDark ? 0.55 : 0.72,
              ));

    final circle = Container(
      width: 36,
      height: 36,
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: bg,
        shape: CircleBorder(
          side: BorderSide(
            color: destructive
                ? style.error.withValues(alpha: 0.24)
                : style.border,
            width: style.borderWidth,
          ),
        ),
      ),
      child: Icon(icon, size: 17, color: fg),
    );

    if (!active) {
      return Opacity(opacity: 0.44, child: circle);
    }

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GrassBagSpringTap(
        pressedScale: 0.92,
        isCircle: true,
        onTap: () {
          if (destructive) {
            GrassBagHaptics.destructive();
          } else {
            GrassBagHaptics.selection();
          }
          onTap!();
        },
        child: circle,
      ),
    );
  }
}

// =============================================================================
// 5. <MediaCard> — Editorial / Audio / Video Cover Content Card
// =============================================================================

/// Independent App-grade media & cover content card (`<MediaCard>`).
///
/// Renders soft theme-derived gradient artwork (or optional cover image),
/// restrained badge/duration pills, optional play control overlay, clean
/// typography hierarchy, and optional playback progress bar — adapting
/// seamlessly across all 5 [MiniAppThemePreset] themes.
class ScriptingMediaCard extends StatelessWidget {
  const ScriptingMediaCard({
    super.key,
    required this.title,
    this.subtitle,
    this.eyebrow,
    this.badge,
    this.duration,
    this.meta,
    this.icon = CupertinoIcons.music_note_2,
    this.imageUrl,
    this.accentColor,
    this.aspectRatio = 16.0 / 9.0,
    this.progress,
    this.compact = false,
    this.playable = false,
    this.isPlaying = false,
    this.onTap,
    this.onPlay,
    this.footer,
  });

  final String title;
  final String? subtitle;
  final String? eyebrow;
  final String? badge;
  final String? duration;
  final String? meta;
  final IconData icon;
  final String? imageUrl;
  final Color? accentColor;
  final double aspectRatio;
  final double? progress;
  final bool compact;
  final bool playable;
  final bool isPlaying;
  final VoidCallback? onTap;
  final VoidCallback? onPlay;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final accent = accentColor ?? style.primary;
    final cardRadius = style.scaleRadius(20.0);
    final clampedRatio = aspectRatio.clamp(1.0, 2.6).toDouble();

    if (compact) {
      return GrassBagNeutralGlassCard(
        key: const ValueKey('scripting-media-card'),
        borderRadius: cardRadius,
        padding: const EdgeInsets.all(12),
        onTap: onTap,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            DecoratedBox(
              decoration: ShapeDecoration(
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(style.scaleRadius(14.0)),
                ),
                shadows: style.highContrast
                    ? null
                    : [
                        BoxShadow(
                          color: Colors.black.withValues(
                            alpha: style.isDark ? 0.30 : 0.10,
                          ),
                          blurRadius: 12,
                          offset: const Offset(0, 4),
                        ),
                      ],
              ),
              child: ClipRSuperellipse(
                borderRadius: BorderRadius.circular(style.scaleRadius(14.0)),
                child: SizedBox(
                  width: 70,
                  height: 70,
                  child: _buildArtwork(context, style, accent, compactArt: true),
                ),
              ),
            ),
            const SizedBox(width: 13),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (eyebrow != null && eyebrow!.trim().isNotEmpty) ...[
                    Text(
                      eyebrow!.trim(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: style.textStyle(
                        fontSize: 11.0,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.2,
                        color: style.isDark
                            ? Color.lerp(accent, Colors.white, 0.24)!
                            : accent,
                      ),
                    ),
                    const SizedBox(height: 2),
                  ],
                  Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: style.textStyle(
                      fontSize: 15.0,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.2,
                      height: 1.24,
                      color: style.text,
                    ),
                  ),
                  if (subtitle != null && subtitle!.trim().isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      subtitle!.trim(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: style.textStyle(
                        fontSize: 12.5,
                        color: style.textSecondary,
                      ),
                    ),
                  ],
                  if (progress != null && progress!.isFinite) ...[
                    const SizedBox(height: 8),
                    _buildProgressBar(style, accent, progress!.clamp(0.0, 1.0)),
                  ] else if (meta != null && meta!.trim().isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Text(
                      meta!.trim(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: style.textStyle(
                        fontSize: 11.5,
                        color: style.textMuted,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (playable || onPlay != null) ...[
              const SizedBox(width: 10),
              _MediaPlayChip(
                isPlaying: isPlaying,
                accent: accent,
                onTap: onPlay ?? onTap,
              ),
            ],
          ],
        ),
      );
    }

    return GrassBagNeutralGlassCard(
      key: const ValueKey('scripting-media-card'),
      borderRadius: cardRadius,
      onTap: onTap,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          AspectRatio(
            aspectRatio: clampedRatio,
            child: _buildArtwork(context, style, accent, compactArt: false),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(15, 13, 15, 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (eyebrow != null && eyebrow!.trim().isNotEmpty) ...[
                  Text(
                    eyebrow!.trim(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: style.textStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.25,
                      color: style.isDark
                          ? Color.lerp(accent, Colors.white, 0.24)!
                          : accent,
                    ),
                  ),
                  const SizedBox(height: 3),
                ],
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: style.textStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.3,
                    height: 1.24,
                    color: style.text,
                  ),
                ),
                if (subtitle != null && subtitle!.trim().isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    subtitle!.trim(),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: style.textStyle(
                      fontSize: 13.0,
                      height: 1.38,
                      color: style.textSecondary,
                    ),
                  ),
                ],
                if (progress != null && progress!.isFinite) ...[
                  const SizedBox(height: 10),
                  _buildProgressBar(style, accent, progress!.clamp(0.0, 1.0)),
                ],
                if ((meta != null && meta!.trim().isNotEmpty) ||
                    footer != null) ...[
                  const SizedBox(height: 9),
                  Row(
                    children: [
                      if (meta != null && meta!.trim().isNotEmpty)
                        Expanded(
                          child: Text(
                            meta!.trim(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: style.textStyle(
                              fontSize: 12.0,
                              color: style.textMuted,
                            ),
                          ),
                        ),
                      if (footer != null) footer!,
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildArtwork(
    BuildContext context,
    GrassBagIos27Style style,
    Color accent, {
    required bool compactArt,
  }) {
    final topColor = style.isDark
        ? Color.lerp(style.surfaceSolid, accent, 0.34)!
        : Color.lerp(style.surfaceSolid, accent, 0.22)!;
    final bottomColor = style.isDark
        ? Color.lerp(style.background, accent, 0.16)!
        : Color.lerp(style.surfaceSecondary, accent, 0.08)!;
    final bloomColor = style.isDark
        ? Color.lerp(accent, Colors.white, 0.25)!.withValues(alpha: 0.26)
        : accent.withValues(alpha: 0.18);

    final hasImage = imageUrl != null &&
        (imageUrl!.startsWith('http://') || imageUrl!.startsWith('https://'));

    final gradientBg = DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [topColor, bottomColor],
        ),
      ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Soft radial ambient glow (zero 45° diagonal plastic slash)
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: RadialGradient(
                center: const Alignment(-0.55, -0.55),
                radius: 1.15,
                colors: [bloomColor, Colors.transparent],
              ),
            ),
          ),
          if (hasImage)
            Image.network(
              imageUrl!,
              fit: BoxFit.cover,
              errorBuilder: (_, __, ___) => const SizedBox.shrink(),
            ),
          Center(
            child: GrassBagFrostedIconBadge(
              icon: icon,
              accent: accent,
              size: compactArt ? 38.0 : 54.0,
              iconSize: compactArt ? 18.0 : 25.0,
            ),
          ),
          if (!compactArt && badge != null && badge!.trim().isNotEmpty)
            Positioned(
              left: 12,
              top: 11,
              child: _MediaOverlayPill(
                label: badge!.trim(),
                style: style,
              ),
            ),
          if (!compactArt && duration != null && duration!.trim().isNotEmpty)
            Positioned(
              right: 12,
              bottom: 11,
              child: _MediaOverlayPill(
                label: duration!.trim(),
                style: style,
                tabular: true,
              ),
            ),
          if (!compactArt && (playable || onPlay != null))
            Positioned(
              left: 12,
              bottom: 11,
              child: _MediaPlayChip(
                isPlaying: isPlaying,
                accent: accent,
                onTap: onPlay ?? onTap,
              ),
            ),
        ],
      ),
    );

    return gradientBg;
  }

  Widget _buildProgressBar(
    GrassBagIos27Style style,
    Color accent,
    double ratio,
  ) {
    final trackColor = style.isDark
        ? Colors.white.withValues(alpha: 0.12)
        : Colors.black.withValues(alpha: 0.08);
    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: SizedBox(
        height: 3.5,
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(color: trackColor),
            FractionallySizedBox(
              alignment: Alignment.centerLeft,
              widthFactor: ratio,
              child: ColoredBox(color: accent),
            ),
          ],
        ),
      ),
    );
  }
}

class _MediaOverlayPill extends StatelessWidget {
  const _MediaOverlayPill({
    required this.label,
    required this.style,
    this.tabular = false,
  });

  final String label;
  final GrassBagIos27Style style;
  final bool tabular;

  @override
  Widget build(BuildContext context) {
    final bg = style.isDark
        ? Colors.black.withValues(alpha: 0.44)
        : Colors.white.withValues(alpha: 0.80);
    final fg = style.text;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
      decoration: ShapeDecoration(
        color: bg,
        shape: StadiumBorder(
          side: BorderSide(
            color: style.border,
            width: style.borderWidth,
          ),
        ),
      ),
      child: Text(
        label,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style.textStyle(
          fontSize: 11.0,
          fontWeight: FontWeight.w600,
          color: fg,
          fontFeatures:
              tabular ? const [ui.FontFeature.tabularFigures()] : null,
        ),
      ),
    );
  }
}

class _MediaPlayChip extends StatelessWidget {
  const _MediaPlayChip({
    required this.isPlaying,
    required this.accent,
    required this.onTap,
  });

  final bool isPlaying;
  final Color accent;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final fill = style.isDark
        ? accent.withValues(alpha: 0.22)
        : accent.withValues(alpha: 0.12);
    final fg = style.isDark
        ? Color.lerp(accent, Colors.white, 0.28)!
        : accent;
    final visual = Container(
      width: 34,
      height: 34,
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: fill,
        shape: CircleBorder(
          side: style.highContrast
              ? BorderSide(color: style.borderStrong, width: 1.0)
              : BorderSide.none,
        ),
      ),
      child: Icon(
        isPlaying ? CupertinoIcons.pause_fill : CupertinoIcons.play_fill,
        size: 15,
        color: fg,
      ),
    );

    if (onTap == null) return visual;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GrassBagSpringTap(
        pressedScale: 0.92,
        isCircle: true,
        onTap: () {
          GrassBagHaptics.selection();
          onTap!();
        },
        child: visual,
      ),
    );
  }
}

// =============================================================================
// 6. <AudioPlayerBar> — Minimalist Liquid Glass Audio Playback Bar
// =============================================================================

/// Minimalist Apple iOS 27 Liquid Glass audio playback control bar
/// (`<AudioPlayerBar>`).
///
/// Includes a soft artwork badge, single-line title & subtitle, interactive
/// hairline progress scrubber with tabular `mm:ss` timestamps, play/pause CTA,
/// and optional previous/next transport buttons.
class ScriptingAudioPlayerBar extends StatelessWidget {
  const ScriptingAudioPlayerBar({
    super.key,
    required this.title,
    this.subtitle,
    this.icon = CupertinoIcons.waveform,
    this.isPlaying = false,
    this.progress = 0.0,
    this.currentSeconds,
    this.durationSeconds,
    this.currentLabel,
    this.durationLabel,
    this.accentColor,
    this.onTogglePlay,
    this.onSeek,
    this.onPrevious,
    this.onNext,
    this.useBackdropFilter = true,
    this.tier = GrassBagGlassTier.liquid,
  });

  final String title;
  final String? subtitle;
  final IconData icon;
  final bool isPlaying;
  final double progress;
  final double? currentSeconds;
  final double? durationSeconds;
  final String? currentLabel;
  final String? durationLabel;
  final Color? accentColor;
  final VoidCallback? onTogglePlay;
  final ValueChanged<double>? onSeek;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;
  final bool useBackdropFilter;
  final GrassBagGlassTier tier;

  /// Formats seconds into `mm:ss` (or `h:mm:ss` when >= 1 hour).
  static String formatDuration(double seconds) {
    if (!seconds.isFinite || seconds <= 0) return '00:00';
    final total = seconds.round();
    final hours = total ~/ 3600;
    final mins = (total % 3600) ~/ 60;
    final secs = total % 60;
    final mm = mins.toString().padLeft(2, '0');
    final ss = secs.toString().padLeft(2, '0');
    if (hours > 0) return '$hours:$mm:$ss';
    return '$mm:$ss';
  }

  double get _resolvedProgress {
    if (durationSeconds != null &&
        durationSeconds!.isFinite &&
        durationSeconds! > 0 &&
        currentSeconds != null &&
        currentSeconds!.isFinite) {
      return (currentSeconds! / durationSeconds!).clamp(0.0, 1.0);
    }
    return progress.isFinite ? progress.clamp(0.0, 1.0) : 0.0;
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final theme = resolveMiniAppShellTheme(context, tier: tier);
    final accent = accentColor ?? style.primary;
    final ratio = _resolvedProgress;

    final resolvedCurrent = currentLabel ??
        (currentSeconds != null
            ? formatDuration(currentSeconds!)
            : (durationSeconds != null
                ? formatDuration(durationSeconds! * ratio)
                : null));
    final resolvedDuration = durationLabel ??
        (durationSeconds != null ? formatDuration(durationSeconds!) : null);

    final artTop = style.isDark
        ? Color.lerp(style.surfaceSolid, accent, 0.36)!
        : Color.lerp(style.surfaceSolid, accent, 0.22)!;
    final artBottom = style.isDark
        ? Color.lerp(style.background, accent, 0.18)!
        : Color.lerp(style.surfaceSecondary, accent, 0.10)!;
    final artRadius = style.scaleRadius(12.0);
    final artIconFg = style.isDark
        ? Color.lerp(accent, Colors.white, 0.32)!
        : accent;

    final artworkThumb = DecoratedBox(
      decoration: ShapeDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [artTop, artBottom],
        ),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(artRadius),
          side: BorderSide(
            color: style.isDark
                ? Colors.white.withValues(alpha: 0.12)
                : Colors.black.withValues(alpha: 0.05),
            width: 0.5,
          ),
        ),
        shadows: style.highContrast
            ? null
            : [
                BoxShadow(
                  color: Colors.black.withValues(
                    alpha: style.isDark ? 0.32 : 0.11,
                  ),
                  blurRadius: 10,
                  offset: const Offset(0, 4),
                ),
              ],
      ),
      child: SizedBox(
        width: 44,
        height: 44,
        child: Icon(icon, size: 20, color: artIconFg),
      ),
    );

    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            artworkThumb,
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: style.textStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.25,
                      color: style.text,
                    ),
                  ),
                  if (subtitle != null && subtitle!.trim().isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!.trim(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: style.textStyle(
                        fontSize: 12.2,
                        color: style.textSecondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            if (onPrevious != null) ...[
              _AudioTransportIconButton(
                key: const ValueKey('scripting-audio-prev'),
                icon: CupertinoIcons.backward_fill,
                onTap: onPrevious,
              ),
              const SizedBox(width: 2),
            ],
            Semantics(
              button: true,
              label: isPlaying ? '暂停' : '播放',
              child: MouseRegion(
                cursor: onTogglePlay != null
                    ? SystemMouseCursors.click
                    : SystemMouseCursors.basic,
                child: GrassBagSpringTap(
                  pressedScale: 0.88,
                  isCircle: true,
                  onTap: () {
                    if (onTogglePlay == null) return;
                    GrassBagHaptics.selection();
                    onTogglePlay!();
                  },
                  child: SizedBox(
                    key: const ValueKey('scripting-audio-play-toggle'),
                    width: 34,
                    height: 34,
                    child: Align(
                      alignment: onNext == null
                          ? Alignment.centerRight
                          : Alignment.center,
                      child: Icon(
                        isPlaying
                            ? CupertinoIcons.pause_fill
                            : CupertinoIcons.play_fill,
                        size: 21,
                        color: style.text,
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (onNext != null) ...[
              const SizedBox(width: 2),
              _AudioTransportIconButton(
                key: const ValueKey('scripting-audio-next'),
                icon: CupertinoIcons.forward_fill,
                alignRight: true,
                onTap: onNext,
              ),
            ],
          ],
        ),
        const SizedBox(height: 13),
        _AudioHairlineScrubber(
          value: ratio,
          accent: accent,
          onChanged: onSeek,
        ),
        if (resolvedCurrent != null || resolvedDuration != null) ...[
          const SizedBox(height: 5),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                resolvedCurrent ?? '',
                style: style.textStyle(
                  fontSize: 11.0,
                  fontWeight: FontWeight.w500,
                  color: style.textMuted,
                  fontFeatures: const [ui.FontFeature.tabularFigures()],
                ),
              ),
              Text(
                resolvedDuration ?? '',
                style: style.textStyle(
                  fontSize: 11.0,
                  fontWeight: FontWeight.w500,
                  color: style.textMuted,
                  fontFeatures: const [ui.FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ],
      ],
    );

    final radiusValue = style.scaleRadius(22.0);
    return _ScriptingRealLiquidGlassSurface(
      key: const ValueKey('scripting-audio-player-bar'),
      theme: theme,
      tier: tier,
      borderRadius: radiusValue,
      elevated: false,
      clearGlass: false,
      interactiveGlow: true,
      useBackdropFilter: useBackdropFilter,
      padding: const EdgeInsets.fromLTRB(15, 14, 15, 12),
      child: content,
    );
  }
}

class _AudioTransportIconButton extends StatelessWidget {
  const _AudioTransportIconButton({
    super.key,
    required this.icon,
    required this.onTap,
    this.alignRight = false,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final bool alignRight;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GrassBagSpringTap(
        pressedScale: 0.88,
        isCircle: true,
        onTap: () {
          GrassBagHaptics.selection();
          onTap?.call();
        },
        child: SizedBox(
          width: 28,
          height: 30,
          child: Align(
            alignment: alignRight ? Alignment.centerRight : Alignment.center,
            child: Icon(
              icon,
              size: 16,
              color: style.text.withValues(alpha: 0.76),
            ),
          ),
        ),
      ),
    );
  }
}

/// Zero-horizontal-inset Apple Music / Podcasts interactive progress rail.
///
/// Aligns pixel-for-pixel with the leading artwork edge & trailing control edge
/// (eliminating Flutter's default 24px Slider overlay gutter), rendering a sleek
/// `4.0px` rounded stadium bar at rest with no chunky white knob and gently
/// expanding to `6.5px` while actively scrubbing.
class _AudioHairlineScrubber extends StatefulWidget {
  const _AudioHairlineScrubber({
    required this.value,
    required this.accent,
    required this.onChanged,
  });

  final double value;
  final Color accent;
  final ValueChanged<double>? onChanged;

  @override
  State<_AudioHairlineScrubber> createState() => _AudioHairlineScrubberState();
}

class _AudioHairlineScrubberState extends State<_AudioHairlineScrubber> {
  bool _scrubbing = false;
  double? _dragRatio;

  void _emitFromLocalX(double dx, double width) {
    if (widget.onChanged == null || width <= 0) return;
    final next = (dx / width).clamp(0.0, 1.0).toDouble();
    setState(() => _dragRatio = next);
    widget.onChanged!(next);
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final ratio = (_scrubbing && _dragRatio != null
            ? _dragRatio!
            : widget.value)
        .clamp(0.0, 1.0)
        .toDouble();
    final trackBg = style.isDark
        ? Colors.white.withValues(alpha: 0.14)
        : Colors.black.withValues(alpha: 0.09);
    final activeFill = style.isDark
        ? Color.lerp(widget.accent, Colors.white, 0.24)!
        : widget.accent;
    final barHeight = _scrubbing ? 6.5 : 4.0;
    final animDuration = style.reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 140);

    return LayoutBuilder(
      builder: (ctx, box) {
        final width = box.maxWidth;
        return Semantics(
          slider: true,
          value: '${(ratio * 100).round()}%',
          child: MouseRegion(
            cursor: widget.onChanged != null
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            child: GestureDetector(
              key: const ValueKey('scripting-audio-scrubber'),
              behavior: HitTestBehavior.opaque,
              onTapDown: widget.onChanged == null
                  ? null
                  : (details) {
                      GrassBagHaptics.selection();
                      _emitFromLocalX(details.localPosition.dx, width);
                    },
              onHorizontalDragStart: widget.onChanged == null
                  ? null
                  : (details) {
                      GrassBagHaptics.selection();
                      setState(() => _scrubbing = true);
                      _emitFromLocalX(details.localPosition.dx, width);
                    },
              onHorizontalDragUpdate: widget.onChanged == null
                  ? null
                  : (details) =>
                      _emitFromLocalX(details.localPosition.dx, width),
              onHorizontalDragEnd: widget.onChanged == null
                  ? null
                  : (_) => setState(() {
                        _scrubbing = false;
                        _dragRatio = null;
                      }),
              onHorizontalDragCancel: () => setState(() {
                _scrubbing = false;
                _dragRatio = null;
              }),
              child: SizedBox(
                height: 16,
                child: Center(
                  child: AnimatedContainer(
                    duration: animDuration,
                    curve: Curves.easeOutCubic,
                    height: barHeight,
                    width: double.infinity,
                    clipBehavior: Clip.antiAlias,
                    decoration: ShapeDecoration(
                      color: trackBg,
                      shape: const StadiumBorder(),
                    ),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: FractionallySizedBox(
                        widthFactor: ratio,
                        heightFactor: 1.0,
                        child: DecoratedBox(
                          decoration: ShapeDecoration(
                            color: activeFill,
                            shape: const StadiumBorder(),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

// =============================================================================
// 7. <ToastBanner> — Lightweight Floating Liquid Glass Notification Banner
// =============================================================================

/// Semantic tone variants for [ScriptingToastBanner].
enum ScriptingToastTone {
  info,
  success,
  warning,
  error;

  static ScriptingToastTone parse(Object? raw) {
    if (raw is ScriptingToastTone) return raw;
    final key = raw?.toString().trim().toLowerCase() ?? '';
    return switch (key) {
      'success' || 'ok' || 'good' || 'positive' => ScriptingToastTone.success,
      'warning' || 'warn' || 'caution' => ScriptingToastTone.warning,
      'error' || 'err' || 'danger' || 'destructive' => ScriptingToastTone.error,
      _ => ScriptingToastTone.info,
    };
  }
}

/// Lightweight floating Apple iOS 27 Liquid Glass notification pill
/// (`<ToastBanner>` / `<Toast>`).
///
/// Features a soft semantic micro-dot (`info` / `success` / `warning` /
/// `error`), real `BackdropFilter` translucency, optional compact action or
/// dismiss control, and safe-area positioning support.
class ScriptingToastBanner extends StatelessWidget {
  const ScriptingToastBanner({
    super.key,
    required this.message,
    this.subtitle,
    this.tone = ScriptingToastTone.info,
    this.icon,
    this.actionLabel,
    this.onAction,
    this.dismissible = false,
    this.onDismiss,
    this.visible = true,
    this.respectSafeArea = false,
    this.tier = GrassBagGlassTier.liquid,
  });

  final String message;
  final String? subtitle;
  final ScriptingToastTone tone;
  final IconData? icon;
  final String? actionLabel;
  final VoidCallback? onAction;
  final bool dismissible;
  final VoidCallback? onDismiss;
  final bool visible;
  final bool respectSafeArea;
  final GrassBagGlassTier tier;

  @override
  Widget build(BuildContext context) {
    if (!visible) return const SizedBox.shrink();
    final style = GrassBagIos27Style.of(context);
    final theme = resolveMiniAppShellTheme(context, tier: tier);

    final Color dotColor = switch (tone) {
      ScriptingToastTone.info => style.primary,
      ScriptingToastTone.success => style.ok,
      ScriptingToastTone.warning => style.warn,
      ScriptingToastTone.error => style.error,
    };

    final hasSubtitle = subtitle != null && subtitle!.trim().isNotEmpty;
    final hasAction =
        actionLabel != null && actionLabel!.trim().isNotEmpty && onAction != null;
    final isCapsule = !hasSubtitle &&
        (miniAppShellUsesBackdropGlass(theme, tier: tier) ||
            style.controlRadius() >= 900.0);
    final radiusValue = isCapsule ? 999.0 : style.scaleRadius(18.0);

    Widget banner = Semantics(
      liveRegion: true,
      label: hasSubtitle ? '$message，${subtitle!.trim()}' : message,
      child: _ScriptingRealLiquidGlassSurface(
        key: ValueKey('scripting-toast-banner-${tone.name}'),
        theme: theme,
        tier: tier,
        isPill: isCapsule,
        borderRadius: radiusValue,
        elevated: false,
        clearGlass: false,
        padding: EdgeInsets.symmetric(
          horizontal: 14,
          vertical: hasSubtitle ? 10 : 9,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            // Semantic luminous micro-dot
            Container(
              key: ValueKey('scripting-toast-dot-${tone.name}'),
              width: 8,
              height: 8,
              decoration: ShapeDecoration(
                color: dotColor,
                shape: const CircleBorder(),
                shadows: style.highContrast
                    ? null
                    : [
                        BoxShadow(
                          color: dotColor.withValues(alpha: 0.36),
                          blurRadius: 6,
                        ),
                      ],
              ),
            ),
            if (icon != null) ...[
              const SizedBox(width: 8),
              Icon(icon, size: 15, color: dotColor),
            ],
            const SizedBox(width: 9),
            Flexible(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    message,
                    maxLines: hasSubtitle ? 1 : 2,
                    overflow: TextOverflow.ellipsis,
                    style: style.textStyle(
                      fontSize: 13.0,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.15,
                      height: 1.28,
                      color: style.text,
                    ),
                  ),
                  if (hasSubtitle) ...[
                    const SizedBox(height: 1.5),
                    Text(
                      subtitle!.trim(),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: style.textStyle(
                        fontSize: 11.5,
                        color: style.textSecondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (hasAction) ...[
              const SizedBox(width: 10),
              Container(
                width: 0.5,
                height: 14,
                color: style.isDark
                    ? Colors.white.withValues(alpha: 0.18)
                    : Colors.black.withValues(alpha: 0.12),
              ),
              const SizedBox(width: 8),
              MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GrassBagSpringTap(
                  pressedScale: 0.94,
                  onTap: () {
                    GrassBagHaptics.selection();
                    onAction!();
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 3,
                    ),
                    child: Text(
                      actionLabel!.trim(),
                      style: style.textStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        letterSpacing: -0.1,
                        color: style.isDark
                            ? Color.lerp(dotColor, Colors.white, 0.34)!
                            : Color.lerp(dotColor, style.text, 0.22)!,
                      ),
                    ),
                  ),
                ),
              ),
            ],
            if (dismissible && onDismiss != null) ...[
              const SizedBox(width: 6),
              MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GrassBagSpringTap(
                  pressedScale: 0.90,
                  isCircle: true,
                  onTap: onDismiss!,
                  child: SizedBox(
                    width: 24,
                    height: 24,
                    child: Icon(
                      CupertinoIcons.xmark,
                      size: 13,
                      color: style.textMuted,
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );

    if (respectSafeArea) {
      final topInset = MediaQuery.paddingOf(context).top;
      banner = Padding(
        padding: EdgeInsets.fromLTRB(16, topInset + 8.0, 16, 0),
        child: banner,
      );
    }

    return Center(child: banner);
  }
}

// =============================================================================
// 8. <Skeleton> — Whisper-Light Frosted Breathing Placeholder
// =============================================================================

/// Shape variants for [ScriptingSkeleton].
enum ScriptingSkeletonVariant {
  rect,
  text,
  circle,
  card;

  static ScriptingSkeletonVariant parse(Object? raw) {
    if (raw is ScriptingSkeletonVariant) return raw;
    final key = raw?.toString().trim().toLowerCase() ?? '';
    return switch (key) {
      'text' || 'line' || 'lines' => ScriptingSkeletonVariant.text,
      'circle' || 'avatar' || 'round' => ScriptingSkeletonVariant.circle,
      'card' || 'panel' => ScriptingSkeletonVariant.card,
      _ => ScriptingSkeletonVariant.rect,
    };
  }
}

/// Restrained, whisper-light frosted breathing skeleton placeholder
/// (`<Skeleton>`).
///
/// Strictly avoids heavy dark/black or stiff opaque gray bars: renders an airy
/// translucent frost band that gently breathes in normal motion and degrades
/// cleanly to a static faint translucent tint when `reduceMotion` is enabled.
class ScriptingSkeleton extends StatefulWidget {
  const ScriptingSkeleton({
    super.key,
    this.variant = ScriptingSkeletonVariant.rect,
    this.width,
    this.height,
    this.borderRadius,
    this.lines = 1,
    this.spacing = 8.0,
  });

  final ScriptingSkeletonVariant variant;
  final double? width;
  final double? height;
  final double? borderRadius;
  final int lines;
  final double spacing;

  @override
  State<ScriptingSkeleton> createState() => _ScriptingSkeletonState();
}

class _ScriptingSkeletonState extends State<ScriptingSkeleton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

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

  void _syncAnimationState() {
    final style = GrassBagIos27Style.of(context);
    if (style.reduceMotion) {
      if (_controller.isAnimating) _controller.stop();
      _controller.value = 0.0;
    } else if (!_controller.isAnimating) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final lineCount = widget.lines.clamp(1, 8);
    final gap = widget.spacing.clamp(4.0, 24.0).toDouble();

    Widget buildBar({
      double? w,
      required double h,
      required double rad,
      bool isCircle = false,
      double widthFactor = 1.0,
    }) {
      return AnimatedBuilder(
        animation: _controller,
        builder: (ctx, _) {
          final pulse = style.reduceMotion
              ? 0.0
              : Curves.easeInOutSine.transform(_controller.value);

          // Ultra-light neutral translucent frost (never heavy black/muddy gray)
          final baseAlpha = style.isDark ? 0.065 : 0.055;
          final peakAlpha = style.isDark ? 0.135 : 0.115;
          final effectiveAlpha = style.reduceMotion
              ? baseAlpha
              : ui.lerpDouble(baseAlpha, peakAlpha, pulse)!;

          final baseColor = style.isDark
              ? Colors.white.withValues(alpha: effectiveAlpha)
              : style.text.withValues(alpha: effectiveAlpha);

          final box = Container(
            width: w,
            height: h,
            decoration: ShapeDecoration(
              color: baseColor,
              shape: isCircle
                  ? const CircleBorder()
                  : RoundedSuperellipseBorder(
                      borderRadius: BorderRadius.circular(rad),
                    ),
            ),
          );

          if (w == null && widthFactor < 1.0) {
            return FractionallySizedBox(
              alignment: Alignment.centerLeft,
              widthFactor: widthFactor,
              child: box,
            );
          }
          return box;
        },
      );
    }

    Widget body;
    switch (widget.variant) {
      case ScriptingSkeletonVariant.circle:
        final diameter = (widget.width ?? widget.height ?? 44.0)
            .clamp(16.0, 140.0)
            .toDouble();
        body = buildBar(
          w: diameter,
          h: diameter,
          rad: diameter * 0.5,
          isCircle: true,
        );
      case ScriptingSkeletonVariant.text:
        final lineH = (widget.height ?? 13.0).clamp(8.0, 36.0).toDouble();
        final rad = widget.borderRadius ?? style.scaleRadius(7.0);
        if (lineCount == 1) {
          body = buildBar(w: widget.width, h: lineH, rad: rad);
        } else {
          body = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < lineCount; i++) ...[
                if (i > 0) SizedBox(height: gap),
                buildBar(
                  w: widget.width,
                  h: lineH,
                  rad: rad,
                  widthFactor: i == lineCount - 1 ? 0.68 : 1.0,
                ),
              ],
            ],
          );
        }
      case ScriptingSkeletonVariant.card:
        final cardRad = widget.borderRadius ?? style.scaleRadius(18.0);
        body = GrassBagNeutralGlassCard(
          borderRadius: cardRad,
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  buildBar(w: 38, h: 38, rad: style.scaleRadius(12.0)),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        buildBar(h: 13, rad: 6, widthFactor: 0.58),
                        const SizedBox(height: 7),
                        buildBar(h: 10, rad: 5, widthFactor: 0.36),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              buildBar(h: 11, rad: 6),
              const SizedBox(height: 7),
              buildBar(h: 11, rad: 6, widthFactor: 0.74),
            ],
          ),
        );
      case ScriptingSkeletonVariant.rect:
        final h = (widget.height ?? 56.0).clamp(8.0, 480.0).toDouble();
        final rad = widget.borderRadius ?? style.scaleRadius(14.0);
        body = buildBar(w: widget.width, h: h, rad: rad);
    }

    return Semantics(
      label: '内容占位中',
      child: KeyedSubtree(
        key: ValueKey('scripting-skeleton-${widget.variant.name}'),
        child: body,
      ),
    );
  }
}

// =============================================================================
// Shared Real Hardware Liquid Glass Surface (Android Impeller Kyant0 / Web / iOS)
// =============================================================================

/// Routes floating Mini-App chrome (`<FloatingActionBar>`, `<ToastBanner>`,
/// `<AudioPlayerBar>`) through GrassBag's authentic hardware [GrassBagGlass]
/// optical engine (Android Impeller Vulkan `KyantLiquidGlass` curved SDF
/// refraction, Web PR #167 `GrassBagWebLiquidGlass`, iOS/macOS paraxial glass)
/// with zero hard dark wireframe borders, degrading cleanly to calm solid /
/// outlined surfaces under `editorial`, `minimalFlat`, `solidNative`,
/// `highContrast`, `reduceTransparency`, and [GrassBagGlassTier.solid].
class _ScriptingRealLiquidGlassSurface extends StatelessWidget {
  const _ScriptingRealLiquidGlassSurface({
    super.key,
    required this.child,
    required this.theme,
    required this.tier,
    required this.borderRadius,
    this.isPill = false,
    this.elevated = false,
    this.clearGlass = false,
    this.interactiveGlow = false,
    this.useBackdropFilter = true,
    this.padding,
  });

  final Widget child;
  final MiniAppThemeData theme;
  final GrassBagGlassTier tier;
  final double borderRadius;
  final bool isPill;
  final bool elevated;
  final bool clearGlass;
  final bool interactiveGlow;
  final bool useBackdropFilter;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final effectiveTier = resolveMiniAppFloatingGlassTier(theme, tier: tier);
    final usesGlass = effectiveTier != GrassBagGlassTier.solid;
    final resolvedRadius = isPill ? 999.0 : borderRadius;

    if (usesGlass && useBackdropFilter) {
      return GrassBagGlass(
        tier: effectiveTier,
        borderRadius: resolvedRadius,
        elevated: elevated,
        clearGlass: clearGlass,
        interactiveGlow: interactiveGlow,
        padding: padding,
        clipBehavior: Clip.antiAlias,
        child: child,
      );
    }

    final side = BorderSide(
      color: theme.highContrast
          ? theme.colors.borderStrong
          : (theme.isDark
              ? Colors.white.withValues(alpha: 0.08)
              : Colors.black.withValues(alpha: 0.06)),
      width: theme.highContrast ? 1.0 : 0.5,
    );
    final shape = isPill
        ? StadiumBorder(side: side)
        : RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(resolvedRadius),
            side: side,
          );
    final inner = padding != null ? Padding(padding: padding!, child: child) : child;
    final clipped = isPill
        ? ClipRRect(borderRadius: BorderRadius.circular(999.0), child: inner)
        : ClipRSuperellipse(
            borderRadius: BorderRadius.circular(resolvedRadius),
            child: inner,
          );
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: theme.colors.surfaceSolid,
        shape: shape,
        shadows: theme.highContrast
            ? null
            : [
                BoxShadow(
                  color: Colors.black.withValues(
                    alpha: theme.isDark ? 0.24 : 0.055,
                  ),
                  blurRadius: 18,
                  offset: const Offset(0, 6),
                ),
                if (!theme.isDark)
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.025),
                    blurRadius: 4,
                    offset: const Offset(0, 1),
                  ),
              ],
      ),
      child: clipped,
    );
  }
}

/// Seamless, borderless secondary action used inside a refractive
/// [ScriptingFloatingActionBar]: renders as pure Apple iOS 27 bare text/icon
/// directly inside crystal Liquid Glass (zero opaque cream/white sticker box!),
/// letting only the primary CTA carry the saturated accent capsule.
class _FloatingGlassSecondaryPill extends StatelessWidget {
  const _FloatingGlassSecondaryPill({
    required this.label,
    required this.onTap,
    this.icon,
  });

  final String label;
  final IconData? icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 15.5, color: style.text),
            const SizedBox(width: 5),
          ],
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style.textStyle(
              fontSize: 13.8,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.15,
              color: style.text,
            ),
          ),
        ],
      ),
    );
    if (onTap == null) {
      return Opacity(opacity: 0.44, child: content);
    }
    return Semantics(
      button: true,
      label: label,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GrassBagSpringTap(
          pressedScale: 0.94,
          borderRadius: 19.0,
          onTap: () {
            GrassBagHaptics.selection();
            onTap!();
          },
          child: content,
        ),
      ),
    );
  }
}
