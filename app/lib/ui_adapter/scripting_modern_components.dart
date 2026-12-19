import 'dart:async';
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

// =============================================================================
// 9. <Map> — Interactive Web Mercator Pan/Zoom Map with Overlays
// =============================================================================

/// Geographic coordinate (WGS-84) with Web Mercator projection helpers.
@immutable
class ScriptingMapCoordinate {
  const ScriptingMapCoordinate({
    required this.latitude,
    required this.longitude,
  });

  final double latitude;
  final double longitude;

  static const double _maxLat = 85.05112878;
  static const double _earthRadiusMeters = 6378137.0;

  /// Projects WGS-84 `(latitude, longitude)` to normalized Web Mercator `[0, 1] x [0, 1]`.
  static Offset latLonToNormalized(double latitude, double longitude) {
    final lat = latitude.clamp(-_maxLat, _maxLat);
    final lon = ((longitude + 180.0) % 360.0 + 360.0) % 360.0 - 180.0;
    final x = (lon + 180.0) / 360.0;
    final latRad = lat * math.pi / 180.0;
    final y = (1.0 -
            math.log(math.tan(latRad) + 1.0 / math.cos(latRad)) / math.pi) /
        2.0;
    return Offset(x.clamp(0.0, 1.0), y.clamp(0.0, 1.0));
  }

  /// Inverse Web Mercator projection from normalized `[0, 1] x [0, 1]` to WGS-84.
  static ScriptingMapCoordinate normalizedToLatLon(double nx, double ny) {
    final lon = nx.clamp(0.0, 1.0) * 360.0 - 180.0;
    final n = math.pi - 2.0 * math.pi * ny.clamp(0.0, 1.0);
    final latRad = math.atan(0.5 * (math.exp(n) - math.exp(-n)));
    final lat = (latRad * 180.0 / math.pi).clamp(-_maxLat, _maxLat);
    return ScriptingMapCoordinate(latitude: lat, longitude: lon);
  }

  /// Projects [coordinate] onto a local viewport of [size] centered at [center]
  /// with Web Mercator zoom level [zoom] (`256 * 2^zoom` world pixels).
  static Offset projectToCanvas(
    ScriptingMapCoordinate coordinate, {
    required ScriptingMapCoordinate center,
    required double zoom,
    required Size size,
  }) {
    final worldSize = 256.0 * math.pow(2.0, zoom.clamp(1.0, 20.0));
    final cNorm = latLonToNormalized(center.latitude, center.longitude);
    final pNorm = latLonToNormalized(coordinate.latitude, coordinate.longitude);
    var dx = (pNorm.dx - cNorm.dx) * worldSize;
    if (dx > worldSize / 2) dx -= worldSize;
    if (dx < -worldSize / 2) dx += worldSize;
    final dy = (pNorm.dy - cNorm.dy) * worldSize;
    return Offset(size.width / 2 + dx, size.height / 2 + dy);
  }

  /// Converts a ground radius in meters at [latitude] and [zoom] to logical pixels.
  static double metersToPixels(double meters, double latitude, double zoom) {
    final latRad = latitude.clamp(-_maxLat, _maxLat) * math.pi / 180.0;
    final worldPixels = 256.0 * math.pow(2.0, zoom.clamp(1.0, 20.0));
    final metersPerPixel =
        (2.0 * math.pi * _earthRadiusMeters * math.cos(latRad)) / worldPixels;
    if (metersPerPixel <= 1e-6) return 0.0;
    return (meters / metersPerPixel).clamp(1.0, 10000.0);
  }

  /// Estimates a Web Mercator zoom level from a coordinate region's deltas.
  static double zoomFromRegion(
    ScriptingMapRegion region,
    Size viewportSize,
  ) {
    final lonDelta = region.longitudeDelta.abs().clamp(0.0002, 360.0);
    final latDelta = region.latitudeDelta.abs().clamp(0.0002, 170.0);
    final w = math.max(120.0, viewportSize.width);
    final h = math.max(120.0, viewportSize.height);
    final zLon = math.log((w / 256.0) * (360.0 / lonDelta)) / math.ln2;
    final zLat = math.log((h / 256.0) * (170.0 / latDelta)) / math.ln2;
    return math.min(zLon, zLat).clamp(2.0, 18.0);
  }
}

/// MapKit-style region (`center`, `latitudeDelta`, `longitudeDelta`).
@immutable
class ScriptingMapRegion {
  const ScriptingMapRegion({
    required this.center,
    this.latitudeDelta = 0.04,
    this.longitudeDelta = 0.04,
  });

  final ScriptingMapCoordinate center;
  final double latitudeDelta;
  final double longitudeDelta;
}

/// MapKit-style camera position (`center`, `zoom`).
@immutable
class ScriptingMapCameraPosition {
  const ScriptingMapCameraPosition({
    required this.center,
    this.zoom = 13.0,
  });

  final ScriptingMapCoordinate center;
  final double zoom;
}

/// Interactive map marker (`<Marker>`).
@immutable
class ScriptingMapMarker {
  const ScriptingMapMarker({
    required this.id,
    required this.coordinate,
    required this.title,
    this.subtitle,
    this.icon = CupertinoIcons.location_solid,
    this.color,
    this.badge,
  });

  final String id;
  final ScriptingMapCoordinate coordinate;
  final String title;
  final String? subtitle;
  final IconData icon;
  final Color? color;
  final String? badge;
}

/// Custom child widget anchored at a geographic coordinate (`<Annotation>`).
@immutable
class ScriptingMapAnnotation {
  const ScriptingMapAnnotation({
    required this.id,
    required this.coordinate,
    required this.child,
    this.title,
  });

  final String id;
  final ScriptingMapCoordinate coordinate;
  final Widget child;
  final String? title;
}

/// Geographic polyline trajectory (`<MapPolyline>`).
@immutable
class ScriptingMapPolyline {
  const ScriptingMapPolyline({
    required this.points,
    this.color,
    this.strokeWidth = 3.2,
    this.dashed = false,
    this.label,
  });

  final List<ScriptingMapCoordinate> points;
  final Color? color;
  final double strokeWidth;
  final bool dashed;
  final String? label;
}

/// Geographic geofence circle (`<MapCircle>`).
@immutable
class ScriptingMapCircle {
  const ScriptingMapCircle({
    required this.center,
    required this.radiusMeters,
    this.fillColor,
    this.strokeColor,
    this.strokeWidth = 1.6,
    this.label,
  });

  final ScriptingMapCoordinate center;
  final double radiusMeters;
  final Color? fillColor;
  final Color? strokeColor;
  final double strokeWidth;
  final String? label;
}

/// Interactive pan/zoom MapKit-parity map (`<Map>`) with Web Mercator
/// projection, vector grid fallback, optional HTTPS tile overlay, markers,
/// custom annotations, polylines, geofence circles, and Liquid Glass HUD.
class ScriptingMapView extends StatefulWidget {
  const ScriptingMapView({
    super.key,
    this.region,
    this.cameraPosition,
    this.markers = const <ScriptingMapMarker>[],
    this.annotations = const <ScriptingMapAnnotation>[],
    this.polylines = const <ScriptingMapPolyline>[],
    this.circles = const <ScriptingMapCircle>[],
    this.height = 240.0,
    this.cornerRadius = 18.0,
    this.tileUrlTemplate,
    this.showControls = true,
    this.showCoordinatesBadge = true,
    this.selectedMarkerId,
    this.onSelectMarker,
    this.onSelectAnnotation,
    this.tier = GrassBagGlassTier.liquid,
  });

  final ScriptingMapRegion? region;
  final ScriptingMapCameraPosition? cameraPosition;
  final List<ScriptingMapMarker> markers;
  final List<ScriptingMapAnnotation> annotations;
  final List<ScriptingMapPolyline> polylines;
  final List<ScriptingMapCircle> circles;
  final double height;
  final double cornerRadius;
  final String? tileUrlTemplate;
  final bool showControls;
  final bool showCoordinatesBadge;
  final String? selectedMarkerId;
  final ValueChanged<ScriptingMapMarker?>? onSelectMarker;
  final ValueChanged<ScriptingMapAnnotation?>? onSelectAnnotation;
  final GrassBagGlassTier tier;

  /// Validates an optional HTTPS tile URL template (`{z}`, `{x}`, `{y}`).
  static bool isAllowedTileTemplate(String? template) {
    if (template == null) return false;
    final trimmed = template.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(
      trimmed.replaceAll('{z}', '1').replaceAll('{x}', '1').replaceAll('{y}', '1'),
    );
    return uri != null && uri.scheme == 'https' && uri.host.isNotEmpty;
  }

  @override
  State<ScriptingMapView> createState() => _ScriptingMapViewState();
}

class _ScriptingMapViewState extends State<ScriptingMapView> {
  late final TransformationController _transformController;
  late double _zoom;
  late ScriptingMapCoordinate _center;
  String? _selectedMarkerId;

  @override
  void initState() {
    super.initState();
    _transformController = TransformationController();
    _selectedMarkerId = widget.selectedMarkerId;
    _initCamera();
  }

  void _initCamera() {
    if (widget.cameraPosition != null) {
      _center = widget.cameraPosition!.center;
      _zoom = widget.cameraPosition!.zoom.clamp(2.0, 18.0);
    } else if (widget.region != null) {
      _center = widget.region!.center;
      _zoom = ScriptingMapCoordinate.zoomFromRegion(
        widget.region!,
        Size(360.0, widget.height),
      );
    } else if (widget.markers.isNotEmpty) {
      var latSum = 0.0;
      var lonSum = 0.0;
      for (final m in widget.markers) {
        latSum += m.coordinate.latitude;
        lonSum += m.coordinate.longitude;
      }
      _center = ScriptingMapCoordinate(
        latitude: latSum / widget.markers.length,
        longitude: lonSum / widget.markers.length,
      );
      _zoom = 13.0;
    } else {
      _center = const ScriptingMapCoordinate(latitude: 37.3346, longitude: -122.0090);
      _zoom = 13.0;
    }
  }

  @override
  void didUpdateWidget(covariant ScriptingMapView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.selectedMarkerId != oldWidget.selectedMarkerId) {
      _selectedMarkerId = widget.selectedMarkerId;
    }
    if (widget.cameraPosition != oldWidget.cameraPosition ||
        widget.region != oldWidget.region) {
      _initCamera();
    }
  }

  @override
  void dispose() {
    _transformController.dispose();
    super.dispose();
  }

  void _adjustZoom(double delta) {
    GrassBagHaptics.selection();
    setState(() {
      _zoom = (_zoom + delta).clamp(2.0, 18.0);
      _transformController.value = Matrix4.identity();
    });
  }

  void _resetCamera() {
    GrassBagHaptics.selection();
    setState(() {
      _initCamera();
      _transformController.value = Matrix4.identity();
    });
  }

  void _selectMarker(ScriptingMapMarker marker) {
    GrassBagHaptics.selection();
    final next = _selectedMarkerId == marker.id ? null : marker.id;
    setState(() => _selectedMarkerId = next);
    widget.onSelectMarker?.call(next != null ? marker : null);
  }

  Widget _buildGlassPillButton({
    required Key key,
    required MiniAppThemeData theme,
    required GrassBagIos27Style style,
    required IconData icon,
    required String semanticLabel,
    required VoidCallback onTap,
  }) {
    return Semantics(
      button: true,
      label: semanticLabel,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          key: key,
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: _ScriptingRealLiquidGlassSurface(
            theme: theme,
            tier: widget.tier,
            borderRadius: 10.0,
            padding: const EdgeInsets.all(6),
            child: Icon(icon, size: 15, color: style.text),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final theme = resolveMiniAppShellTheme(context, tier: widget.tier);
    final resolvedRadius = style.scaleRadius(widget.cornerRadius);
    final selectedMarker = widget.markers
        .where((m) => m.id == _selectedMarkerId)
        .firstOrNull;
    final useTileUrl = ScriptingMapView.isAllowedTileTemplate(widget.tileUrlTemplate);

    return ClipRSuperellipse(
      borderRadius: BorderRadius.circular(resolvedRadius),
      child: Container(
        key: const ValueKey('scripting-map-view'),
        height: widget.height,
        decoration: ShapeDecoration(
          color: style.isDark ? const Color(0xFF141B26) : const Color(0xFFEAF2FA),
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(resolvedRadius),
            side: BorderSide(color: style.border, width: style.borderWidth),
          ),
        ),
        child: LayoutBuilder(
          builder: (_, box) {
            final viewport = Size(
              box.maxWidth.isFinite && box.maxWidth > 0 ? box.maxWidth : 360.0,
              box.maxHeight.isFinite && box.maxHeight > 0 ? box.maxHeight : widget.height,
            );

            return Stack(
              children: [
                Positioned.fill(
                  child: InteractiveViewer(
                    key: const ValueKey('scripting-map-interactive-viewer'),
                    transformationController: _transformController,
                    minScale: 0.65,
                    maxScale: 4.0,
                    boundaryMargin: const EdgeInsets.all(80),
                    child: SizedBox(
                      width: viewport.width,
                      height: viewport.height,
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          if (useTileUrl)
                            Positioned.fill(
                              child: _ScriptingMapTileBackdrop(
                                template: widget.tileUrlTemplate!,
                                center: _center,
                                zoom: _zoom.round().clamp(2, 18),
                              ),
                            ),
                          Positioned.fill(
                            child: CustomPaint(
                              painter: _ScriptingVectorMapPainter(
                                center: _center,
                                zoom: _zoom,
                                isDark: style.isDark,
                                accent: style.primary,
                                polylines: widget.polylines,
                                circles: widget.circles,
                                mutedBackground: useTileUrl,
                              ),
                            ),
                          ),
                          for (final ann in widget.annotations)
                            _buildPositionedAnnotation(ann, viewport),
                          for (final marker in widget.markers)
                            _buildPositionedMarker(
                              marker,
                              viewport,
                              style,
                              theme,
                              selected: marker.id == _selectedMarkerId,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (widget.showCoordinatesBadge)
                  Positioned(
                    top: 10,
                    left: 10,
                    child: IgnorePointer(
                      child: _ScriptingRealLiquidGlassSurface(
                        key: const ValueKey('scripting-map-hud-badge'),
                        theme: theme,
                        tier: widget.tier,
                        isPill: true,
                        borderRadius: 999,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              CupertinoIcons.map_pin_ellipse,
                              size: 13,
                              color: style.primary,
                            ),
                            const SizedBox(width: 5),
                            Text(
                              '${_center.latitude.toStringAsFixed(3)}, ${_center.longitude.toStringAsFixed(3)} · Z${_zoom.toStringAsFixed(1)}',
                              style: style.textStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                color: style.text,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                if (widget.showControls)
                  Positioned(
                    top: 10,
                    right: 10,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _buildGlassPillButton(
                          key: const ValueKey('scripting-map-zoom-in'),
                          theme: theme,
                          style: style,
                          icon: CupertinoIcons.plus,
                          semanticLabel: '放大地图',
                          onTap: () => _adjustZoom(1.0),
                        ),
                        const SizedBox(height: 6),
                        _buildGlassPillButton(
                          key: const ValueKey('scripting-map-zoom-out'),
                          theme: theme,
                          style: style,
                          icon: CupertinoIcons.minus,
                          semanticLabel: '缩小地图',
                          onTap: () => _adjustZoom(-1.0),
                        ),
                        const SizedBox(height: 6),
                        _buildGlassPillButton(
                          key: const ValueKey('scripting-map-reset'),
                          theme: theme,
                          style: style,
                          icon: CupertinoIcons.location_north,
                          semanticLabel: '重置视角',
                          onTap: _resetCamera,
                        ),
                      ],
                    ),
                  ),
                if (selectedMarker != null)
                  Positioned(
                    left: 12,
                    right: 12,
                    bottom: 10,
                    child: _ScriptingRealLiquidGlassSurface(
                      key: const ValueKey('scripting-map-callout'),
                      theme: theme,
                      tier: widget.tier,
                      borderRadius: 14,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 9,
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 30,
                            height: 30,
                            decoration: BoxDecoration(
                              color: (selectedMarker.color ?? style.primary)
                                  .withValues(alpha: style.isDark ? 0.26 : 0.14),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              selectedMarker.icon,
                              size: 16,
                              color: selectedMarker.color ?? style.primary,
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  selectedMarker.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: style.textStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w700,
                                    color: style.text,
                                  ),
                                ),
                                if (selectedMarker.subtitle != null &&
                                    selectedMarker.subtitle!.isNotEmpty)
                                  Text(
                                    selectedMarker.subtitle!,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: style.textStyle(
                                      fontSize: 11.5,
                                      color: style.textSecondary,
                                    ),
                                  )
                                else
                                  Text(
                                    '${selectedMarker.coordinate.latitude.toStringAsFixed(4)}, ${selectedMarker.coordinate.longitude.toStringAsFixed(4)}',
                                    style: style.textStyle(
                                      fontSize: 11,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                      color: style.textMuted,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          GestureDetector(
                            onTap: () {
                              setState(() => _selectedMarkerId = null);
                              widget.onSelectMarker?.call(null);
                            },
                            child: Icon(
                              CupertinoIcons.xmark_circle_fill,
                              size: 18,
                              color: style.textMuted,
                            ),
                          ),
                        ],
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

  Widget _buildPositionedAnnotation(ScriptingMapAnnotation ann, Size viewport) {
    final pos = ScriptingMapCoordinate.projectToCanvas(
      ann.coordinate,
      center: _center,
      zoom: _zoom,
      size: viewport,
    );
    return Positioned(
      left: pos.dx - 16,
      top: pos.dy - 16,
      child: GestureDetector(
        key: ValueKey('scripting-map-annotation-${ann.id}'),
        onTap: () {
          GrassBagHaptics.selection();
          widget.onSelectAnnotation?.call(ann);
        },
        child: ann.child,
      ),
    );
  }

  Widget _buildPositionedMarker(
    ScriptingMapMarker marker,
    Size viewport,
    GrassBagIos27Style style,
    MiniAppThemeData theme, {
    required bool selected,
  }) {
    final pos = ScriptingMapCoordinate.projectToCanvas(
      marker.coordinate,
      center: _center,
      zoom: _zoom,
      size: viewport,
    );
    final tint = marker.color ?? style.primary;
    return Positioned(
      left: pos.dx - 18,
      top: pos.dy - 32,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          key: ValueKey('scripting-map-marker-${marker.id}'),
          onTap: () => _selectMarker(marker),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedScale(
                scale: selected ? 1.18 : 1.0,
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutBack,
                child: Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: tint,
                    shape: BoxShape.circle,
                    border: Border.all(color: Colors.white, width: 2.0),
                    boxShadow: [
                      BoxShadow(
                        color: tint.withValues(alpha: 0.42),
                        blurRadius: selected ? 12 : 6,
                        offset: const Offset(0, 3),
                      ),
                    ],
                  ),
                  child: Icon(marker.icon, size: 15, color: Colors.white),
                ),
              ),
              const SizedBox(height: 2),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                decoration: BoxDecoration(
                  color: style.isDark
                      ? Colors.black.withValues(alpha: 0.72)
                      : Colors.white.withValues(alpha: 0.90),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  marker.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style.textStyle(
                    fontSize: 9.5,
                    fontWeight: FontWeight.w700,
                    color: style.text,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ScriptingMapTileBackdrop extends StatelessWidget {
  const _ScriptingMapTileBackdrop({
    required this.template,
    required this.center,
    required this.zoom,
  });

  final String template;
  final ScriptingMapCoordinate center;
  final int zoom;

  @override
  Widget build(BuildContext context) {
    final norm = ScriptingMapCoordinate.latLonToNormalized(
      center.latitude,
      center.longitude,
    );
    final n = 1 << zoom;
    final tileX = (norm.dx * n).floor().clamp(0, n - 1);
    final tileY = (norm.dy * n).floor().clamp(0, n - 1);
    final url = template
        .replaceAll('{z}', '$zoom')
        .replaceAll('{x}', '$tileX')
        .replaceAll('{y}', '$tileY');
    return Image.network(
      url,
      fit: BoxFit.cover,
      errorBuilder: (_, __, ___) => const SizedBox.shrink(),
    );
  }
}

class _ScriptingVectorMapPainter extends CustomPainter {
  const _ScriptingVectorMapPainter({
    required this.center,
    required this.zoom,
    required this.isDark,
    required this.accent,
    required this.polylines,
    required this.circles,
    required this.mutedBackground,
  });

  final ScriptingMapCoordinate center;
  final double zoom;
  final bool isDark;
  final Color accent;
  final List<ScriptingMapPolyline> polylines;
  final List<ScriptingMapCircle> circles;
  final bool mutedBackground;

  @override
  void paint(Canvas canvas, Size size) {
    if (!mutedBackground) {
      // Base cartographic land gradient
      final landPaint = Paint()
        ..shader = LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: isDark
              ? const [Color(0xFF16202C), Color(0xFF101822)]
              : const [Color(0xFFF2F6FA), Color(0xFFE6EFF7)],
        ).createShader(Offset.zero & size);
      canvas.drawRect(Offset.zero & size, landPaint);

      // Stylized water & park blocks anchored to world coordinates
      final waterPaint = Paint()
        ..color = isDark
            ? const Color(0xFF1B334B).withValues(alpha: 0.65)
            : const Color(0xFFCDE5FA).withValues(alpha: 0.78);
      final parkPaint = Paint()
        ..color = isDark
            ? const Color(0xFF1B362A).withValues(alpha: 0.55)
            : const Color(0xFFD5EEDB).withValues(alpha: 0.72);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(size.width * 0.62, size.height * 0.08, size.width * 0.34, size.height * 0.36),
          const Radius.circular(28),
        ),
        waterPaint,
      );
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(size.width * 0.06, size.height * 0.54, size.width * 0.32, size.height * 0.34),
          const Radius.circular(22),
        ),
        parkPaint,
      );

      // Web Mercator graticule grid + arterial roads
      final gridPaint = Paint()
        ..color = (isDark ? Colors.white : const Color(0xFF334155))
            .withValues(alpha: isDark ? 0.06 : 0.07)
        ..strokeWidth = 0.8;
      final roadPaint = Paint()
        ..color = isDark
            ? Colors.white.withValues(alpha: 0.11)
            : Colors.white.withValues(alpha: 0.86)
        ..strokeWidth = 3.0
        ..strokeCap = StrokeCap.round;

      const step = 44.0;
      for (double x = 0; x <= size.width; x += step) {
        canvas.drawLine(Offset(x, 0), Offset(x, size.height), gridPaint);
      }
      for (double y = 0; y <= size.height; y += step) {
        canvas.drawLine(Offset(0, y), Offset(size.width, y), gridPaint);
      }
      canvas.drawLine(
        Offset(0, size.height * 0.38),
        Offset(size.width, size.height * 0.44),
        roadPaint,
      );
      canvas.drawLine(
        Offset(size.width * 0.46, 0),
        Offset(size.width * 0.52, size.height),
        roadPaint,
      );
    }

    // 1. Render MapCircles (geofences)
    for (final circle in circles) {
      final centerPt = ScriptingMapCoordinate.projectToCanvas(
        circle.center,
        center: center,
        zoom: zoom,
        size: size,
      );
      final radiusPx = ScriptingMapCoordinate.metersToPixels(
        circle.radiusMeters,
        circle.center.latitude,
        zoom,
      );
      final base = circle.strokeColor ?? accent;
      canvas.drawCircle(
        centerPt,
        radiusPx,
        Paint()
          ..color = circle.fillColor ?? base.withValues(alpha: isDark ? 0.22 : 0.15)
          ..style = PaintingStyle.fill,
      );
      canvas.drawCircle(
        centerPt,
        radiusPx,
        Paint()
          ..color = base.withValues(alpha: 0.85)
          ..style = PaintingStyle.stroke
          ..strokeWidth = circle.strokeWidth,
      );
    }

    // 2. Render MapPolylines (trajectories)
    for (final line in polylines) {
      if (line.points.length < 2) continue;
      final pts = [
        for (final p in line.points)
          ScriptingMapCoordinate.projectToCanvas(
            p,
            center: center,
            zoom: zoom,
            size: size,
          ),
      ];
      final path = Path()..moveTo(pts.first.dx, pts.first.dy);
      for (var i = 1; i < pts.length; i++) {
        path.lineTo(pts[i].dx, pts[i].dy);
      }
      final lineColor = line.color ?? accent;
      // Soft halo under trajectory
      canvas.drawPath(
        path,
        Paint()
          ..color = lineColor.withValues(alpha: 0.24)
          ..style = PaintingStyle.stroke
          ..strokeWidth = line.strokeWidth + 4.0
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
      if (line.dashed) {
        final dashed = Path();
        for (final metric in path.computeMetrics()) {
          for (double d = 0; d < metric.length; d += 12) {
            dashed.addPath(
              metric.extractPath(d, math.min(metric.length, d + 7)),
              Offset.zero,
            );
          }
        }
        canvas.drawPath(
          dashed,
          Paint()
            ..color = lineColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = line.strokeWidth
            ..strokeCap = StrokeCap.round,
        );
      } else {
        canvas.drawPath(
          path,
          Paint()
            ..color = lineColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = line.strokeWidth
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round,
        );
      }
      // Route endpoints
      canvas.drawCircle(pts.first, 4.5, Paint()..color = Colors.white);
      canvas.drawCircle(pts.first, 3.0, Paint()..color = lineColor);
      canvas.drawCircle(pts.last, 4.5, Paint()..color = Colors.white);
      canvas.drawCircle(pts.last, 3.0, Paint()..color = lineColor);
    }
  }

  @override
  bool shouldRepaint(covariant _ScriptingVectorMapPainter old) =>
      old.center != center ||
      old.zoom != zoom ||
      old.isDark != isDark ||
      old.polylines != polylines ||
      old.circles != circles ||
      old.mutedBackground != mutedBackground;
}

// =============================================================================
// 10. <VideoPlayer> / <AVPlayerView> — Interactive Playback Controller Shell
// =============================================================================

/// Playback lifecycle state for [ScriptingVideoPlayerView].
enum ScriptingVideoPlayerState { idle, loading, playing, paused, ended, error }

/// Interactive Apple AVPlayerView-parity video player controller shell
/// (`<VideoPlayer>` / `<AVPlayerView>`).
///
/// Features 16:9 or custom aspect ratio canvas, poster cover image, play/pause,
/// interactive `Slider` scrubber with tabular timecodes, mute/volume toggle,
/// playback rate cycling (`0.5x` / `1x` / `1.5x` / `2x`), loop toggle,
/// fullscreen toggle, URL scheme guard, and full event callbacks.
class ScriptingVideoPlayerView extends StatefulWidget {
  const ScriptingVideoPlayerView({
    super.key,
    this.url,
    this.title,
    this.subtitle,
    this.posterUrl,
    this.posterBuilder,
    this.aspectRatio = 16 / 9,
    this.duration = const Duration(seconds: 120),
    this.initialPosition = Duration.zero,
    this.autoPlay = false,
    this.loop = false,
    this.initialMuted = false,
    this.initialVolume = 1.0,
    this.initialPlaybackRate = 1.0,
    this.showControls = true,
    this.cornerRadius = 18.0,
    this.onPlay,
    this.onPause,
    this.onEnded,
    this.onTimeUpdate,
    this.onError,
    this.onFullscreenToggle,
    this.onOpenExternal,
    this.tier = GrassBagGlassTier.liquid,
  });

  final String? url;
  final String? title;
  final String? subtitle;
  final String? posterUrl;
  final WidgetBuilder? posterBuilder;
  final double aspectRatio;
  final Duration duration;
  final Duration initialPosition;
  final bool autoPlay;
  final bool loop;
  final bool initialMuted;
  final double initialVolume;
  final double initialPlaybackRate;
  final bool showControls;
  final double cornerRadius;
  final VoidCallback? onPlay;
  final VoidCallback? onPause;
  final VoidCallback? onEnded;
  final void Function(Duration position, Duration duration)? onTimeUpdate;
  final ValueChanged<String>? onError;
  final ValueChanged<bool>? onFullscreenToggle;
  final ValueChanged<String>? onOpenExternal;
  final GrassBagGlassTier tier;

  static const List<double> supportedRates = <double>[0.5, 1.0, 1.5, 2.0];

  /// Validates that non-empty video URLs use `http` or `https`.
  static bool isValidVideoUrl(String? rawUrl) {
    if (rawUrl == null || rawUrl.trim().isEmpty) return true;
    final uri = Uri.tryParse(rawUrl.trim());
    return uri != null &&
        (uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host.isNotEmpty;
  }

  /// Formats a duration as `MM:SS` or `HH:MM:SS`.
  static String formatDuration(Duration d) {
    final totalSecs = d.inSeconds.clamp(0, 359999);
    final hrs = totalSecs ~/ 3600;
    final mins = (totalSecs % 3600) ~/ 60;
    final secs = totalSecs % 60;
    final mm = mins.toString().padLeft(2, '0');
    final ss = secs.toString().padLeft(2, '0');
    return hrs > 0 ? '$hrs:$mm:$ss' : '$mm:$ss';
  }

  @override
  State<ScriptingVideoPlayerView> createState() =>
      _ScriptingVideoPlayerViewState();
}

class _ScriptingVideoPlayerViewState extends State<ScriptingVideoPlayerView> {
  static const Duration _tickInterval = Duration(milliseconds: 250);

  late ScriptingVideoPlayerState _state;
  late Duration _position;
  late bool _muted;
  late double _volume;
  late double _playbackRate;
  late bool _loop;
  bool _isFullscreen = false;
  String? _errorMessage;
  Timer? _timer;

  Duration get _safeDuration =>
      widget.duration > Duration.zero ? widget.duration : const Duration(seconds: 1);

  @override
  void initState() {
    super.initState();
    _muted = widget.initialMuted;
    _volume = widget.initialVolume.clamp(0.0, 1.0);
    _playbackRate = _nearestSupportedRate(widget.initialPlaybackRate);
    _loop = widget.loop;
    _position = _clampPosition(widget.initialPosition);

    if (!ScriptingVideoPlayerView.isValidVideoUrl(widget.url)) {
      _state = ScriptingVideoPlayerState.error;
      _errorMessage = '不支持的视频协议（仅允许 http/https）';
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onError?.call(_errorMessage!);
      });
    } else if (widget.autoPlay) {
      _state = ScriptingVideoPlayerState.playing;
      _startTimer();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onPlay?.call();
      });
    } else {
      _state = ScriptingVideoPlayerState.idle;
    }
  }

  @override
  void didUpdateWidget(covariant ScriptingVideoPlayerView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.loop != oldWidget.loop) {
      _loop = widget.loop;
    }
    if (widget.url != oldWidget.url) {
      if (!ScriptingVideoPlayerView.isValidVideoUrl(widget.url)) {
        _stopTimer();
        _state = ScriptingVideoPlayerState.error;
        _errorMessage = '不支持的视频协议（仅允许 http/https）';
        widget.onError?.call(_errorMessage!);
      } else if (_state == ScriptingVideoPlayerState.error) {
        _errorMessage = null;
        _state = ScriptingVideoPlayerState.idle;
      }
    }
  }

  @override
  void dispose() {
    _stopTimer();
    super.dispose();
  }

  double _nearestSupportedRate(double r) {
    var best = 1.0;
    var bestDiff = double.infinity;
    for (final candidate in ScriptingVideoPlayerView.supportedRates) {
      final diff = (candidate - r).abs();
      if (diff < bestDiff) {
        bestDiff = diff;
        best = candidate;
      }
    }
    return best;
  }

  Duration _clampPosition(Duration pos) {
    if (pos < Duration.zero) return Duration.zero;
    if (pos > _safeDuration) return _safeDuration;
    return pos;
  }

  void _startTimer() {
    _stopTimer();
    _timer = Timer.periodic(_tickInterval, (_) {
      if (!mounted || _state != ScriptingVideoPlayerState.playing) return;
      final stepMs = (_tickInterval.inMilliseconds * _playbackRate).round();
      final next = _position + Duration(milliseconds: stepMs);
      if (next >= _safeDuration) {
        if (_loop) {
          setState(() => _position = Duration.zero);
          widget.onTimeUpdate?.call(_position, _safeDuration);
        } else {
          _stopTimer();
          setState(() {
            _position = _safeDuration;
            _state = ScriptingVideoPlayerState.ended;
          });
          widget.onTimeUpdate?.call(_position, _safeDuration);
          widget.onEnded?.call();
        }
      } else {
        setState(() => _position = next);
        widget.onTimeUpdate?.call(_position, _safeDuration);
      }
    });
  }

  void _stopTimer() {
    _timer?.cancel();
    _timer = null;
  }

  void _togglePlayPause() {
    if (_state == ScriptingVideoPlayerState.error) return;
    GrassBagHaptics.selection();
    if (_state == ScriptingVideoPlayerState.playing) {
      _stopTimer();
      setState(() => _state = ScriptingVideoPlayerState.paused);
      widget.onPause?.call();
    } else {
      if (_state == ScriptingVideoPlayerState.ended ||
          _position >= _safeDuration) {
        _position = Duration.zero;
      }
      setState(() => _state = ScriptingVideoPlayerState.playing);
      _startTimer();
      widget.onPlay?.call();
    }
  }

  void _seekTo(double ratio) {
    final targetMs = (_safeDuration.inMilliseconds * ratio.clamp(0.0, 1.0)).round();
    final nextPos = Duration(milliseconds: targetMs);
    setState(() {
      _position = nextPos;
      if (_state == ScriptingVideoPlayerState.ended && nextPos < _safeDuration) {
        _state = ScriptingVideoPlayerState.paused;
      }
    });
    widget.onTimeUpdate?.call(_position, _safeDuration);
  }

  void _toggleMute() {
    GrassBagHaptics.selection();
    setState(() {
      _muted = !_muted;
      if (!_muted && _volume <= 0.01) _volume = 0.8;
    });
  }

  void _cycleRate() {
    GrassBagHaptics.selection();
    final rates = ScriptingVideoPlayerView.supportedRates;
    final idx = rates.indexOf(_playbackRate);
    final next = rates[(idx + 1) % rates.length];
    setState(() => _playbackRate = next);
  }

  void _toggleLoop() {
    GrassBagHaptics.selection();
    setState(() => _loop = !_loop);
  }

  void _toggleFullscreen() {
    GrassBagHaptics.selection();
    setState(() => _isFullscreen = !_isFullscreen);
    widget.onFullscreenToggle?.call(_isFullscreen);
  }

  String _rateLabel(double rate) =>
      rate == rate.roundToDouble() ? '${rate.round()}x' : '${rate.toStringAsFixed(1)}x';

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final theme = resolveMiniAppShellTheme(context, tier: widget.tier);
    final resolvedRadius = style.scaleRadius(widget.cornerRadius);
    final isPlaying = _state == ScriptingVideoPlayerState.playing;
    final isError = _state == ScriptingVideoPlayerState.error;
    final progress = (_position.inMilliseconds / _safeDuration.inMilliseconds)
        .clamp(0.0, 1.0);
    final displayTitle = (widget.title != null && widget.title!.trim().isNotEmpty)
        ? widget.title!.trim()
        : ((widget.url != null && widget.url!.trim().isNotEmpty)
            ? widget.url!.trim().split('/').last
            : '视频播放器');

    return ClipRSuperellipse(
      borderRadius: BorderRadius.circular(resolvedRadius),
      child: AspectRatio(
        aspectRatio: widget.aspectRatio.clamp(0.5, 3.0),
        child: Container(
          key: const ValueKey('scripting-video-player'),
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF0E131D), Color(0xFF1A2233)],
            ),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              // Poster cover or ambient cinema backdrop
              if (widget.posterBuilder != null)
                widget.posterBuilder!(context)
              else if (widget.posterUrl != null &&
                  widget.posterUrl!.trim().isNotEmpty)
                Image.network(
                  widget.posterUrl!.trim(),
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                ),
              // Subtle vignette for legible controls
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.black.withValues(alpha: 0.44),
                      Colors.transparent,
                      Colors.black.withValues(alpha: 0.72),
                    ],
                    stops: const [0.0, 0.45, 1.0],
                  ),
                ),
              ),
              // Top header bar (title + status pill)
              Positioned(
                top: 10,
                left: 12,
                right: 12,
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            displayTitle,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: style.textStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                            ),
                          ),
                          if (widget.subtitle != null &&
                              widget.subtitle!.trim().isNotEmpty)
                            Text(
                              widget.subtitle!.trim(),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: style.textStyle(
                                fontSize: 11,
                                color: Colors.white.withValues(alpha: 0.72),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      key: const ValueKey('scripting-video-state-badge'),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: isError
                            ? const Color(0xFFFF3B30).withValues(alpha: 0.85)
                            : Colors.white.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        _state.name.toUpperCase(),
                        style: style.textStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w700,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              // Center Play/Pause or Error indicator
              Center(
                child: isError
                    ? Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 20),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(
                              CupertinoIcons.exclamationmark_triangle_fill,
                              size: 28,
                              color: Color(0xFFFF453A),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              _errorMessage ?? '播放错误',
                              textAlign: TextAlign.center,
                              style: style.textStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: Colors.white,
                              ),
                            ),
                          ],
                        ),
                      )
                    : GestureDetector(
                        key: const ValueKey('scripting-video-center-play'),
                        onTap: _togglePlayPause,
                        child: Container(
                          width: 52,
                          height: 52,
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.45),
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.35),
                              width: 1.0,
                            ),
                          ),
                          child: Icon(
                            isPlaying
                                ? CupertinoIcons.pause_fill
                                : CupertinoIcons.play_fill,
                            size: 24,
                            color: Colors.white,
                          ),
                        ),
                      ),
              ),
              // Bottom Liquid Glass playback control bar
              if (widget.showControls)
                Positioned(
                  left: 10,
                  right: 10,
                  bottom: 10,
                  child: _ScriptingRealLiquidGlassSurface(
                    key: const ValueKey('scripting-video-controls'),
                    theme: theme,
                    tier: widget.tier,
                    borderRadius: 14,
                    padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Text(
                              ScriptingVideoPlayerView.formatDuration(_position),
                              key: const ValueKey('scripting-video-current-time'),
                              style: style.textStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                color: style.text,
                              ),
                            ),
                            Expanded(
                              child: SliderTheme(
                                data: SliderTheme.of(context).copyWith(
                                  trackHeight: 3.0,
                                  thumbShape: const RoundSliderThumbShape(
                                    enabledThumbRadius: 6.0,
                                  ),
                                  overlayShape: const RoundSliderOverlayShape(
                                    overlayRadius: 12.0,
                                  ),
                                  activeTrackColor: style.primary,
                                  inactiveTrackColor: style.borderStrong
                                      .withValues(alpha: 0.45),
                                  thumbColor: style.primary,
                                ),
                                child: Slider(
                                  key: const ValueKey('scripting-video-slider'),
                                  value: progress,
                                  onChanged: isError ? null : _seekTo,
                                ),
                              ),
                            ),
                            Text(
                              ScriptingVideoPlayerView.formatDuration(_safeDuration),
                              key: const ValueKey('scripting-video-total-time'),
                              style: style.textStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w500,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                color: style.textSecondary,
                              ),
                            ),
                          ],
                        ),
                        Row(
                          children: [
                            _VideoControlIconButton(
                              key: const ValueKey('scripting-video-play-btn'),
                              icon: isPlaying
                                  ? CupertinoIcons.pause_fill
                                  : CupertinoIcons.play_fill,
                              color: style.text,
                              onTap: isError ? null : _togglePlayPause,
                            ),
                            const SizedBox(width: 6),
                            _VideoControlIconButton(
                              key: const ValueKey('scripting-video-mute-btn'),
                              icon: _muted || _volume <= 0.01
                                  ? CupertinoIcons.volume_off
                                  : CupertinoIcons.volume_up,
                              color: _muted ? style.textMuted : style.text,
                              onTap: _toggleMute,
                            ),
                            const Spacer(),
                            GestureDetector(
                              key: const ValueKey('scripting-video-rate-btn'),
                              onTap: _cycleRate,
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 7,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: style.surfaceSecondary,
                                  borderRadius: BorderRadius.circular(7),
                                ),
                                child: Text(
                                  _rateLabel(_playbackRate),
                                  style: style.textStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w700,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                    color: style.text,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                            _VideoControlIconButton(
                              key: const ValueKey('scripting-video-loop-btn'),
                              icon: CupertinoIcons.repeat,
                              color: _loop ? style.primary : style.textMuted,
                              onTap: _toggleLoop,
                            ),
                            const SizedBox(width: 6),
                            _VideoControlIconButton(
                              key: const ValueKey('scripting-video-fullscreen-btn'),
                              icon: _isFullscreen
                                  ? CupertinoIcons.fullscreen_exit
                                  : CupertinoIcons.fullscreen,
                              color: style.text,
                              onTap: _toggleFullscreen,
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _VideoControlIconButton extends StatelessWidget {
  const _VideoControlIconButton({
    super.key,
    required this.icon,
    required this.color,
    required this.onTap,
  });

  final IconData icon;
  final Color color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: onTap != null ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: SizedBox(
          width: 28,
          height: 28,
          child: Center(
            child: Icon(icon, size: 16, color: color),
          ),
        ),
      ),
    );
  }
}
