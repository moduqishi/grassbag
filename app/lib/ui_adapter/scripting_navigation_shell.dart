import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../theme/grassbag_glass.dart';
import '../theme/grassbag_theme.dart';
import 'mini_app_floating_capsule.dart';
import 'mini_app_theme.dart';

/// Resolves the active [MiniAppThemeData] for Phase 2 navigation & modal shells.
///
/// Reads [MiniAppThemeScope.maybeOf] first and smoothly falls back to a default
/// `liquidGlass` theme derived from ambient [Theme], [MediaQuery], and
/// [GrassBagTokens] when rendered outside an explicit [MiniAppThemeScope].
/// Accessibility & solid-tier guardrails (`highContrast`, `reduceMotion`,
/// `GrassBagGlassTier.solid`) are always honored.
MiniAppThemeData resolveMiniAppShellTheme(
  BuildContext context, {
  GrassBagGlassTier? tier,
}) {
  final mqHighContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
  final mqReduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
  final effectiveTier = tier ?? resolveAmbientGlassTier(context);
  final forceSolid = effectiveTier == GrassBagGlassTier.solid;

  final scoped = MiniAppThemeScope.maybeOf(context);
  if (scoped != null) {
    final needsHardening = (mqHighContrast && !scoped.highContrast) ||
        (mqReduceMotion && !scoped.reduceMotion) ||
        (forceSolid && scoped.glassTier != GrassBagGlassTier.solid);
    if (!needsHardening) return scoped;
    return MiniAppThemeResolver.resolve(
      config: MiniAppThemeConfig(
        preset: scoped.preset,
        surfaceStyle: scoped.requestedSurfaceStyle,
        colorScheme: scoped.isDark
            ? MiniAppColorSchemePreference.dark
            : MiniAppColorSchemePreference.light,
        accentColor: MiniAppThemeColorUtils.toCssColor(scoped.colors.primary),
        glassBlur: scoped.surface.glassBlur,
        glassOpacity: scoped.surface.glassOpacity,
        radiusScale: scoped.radiusScale,
        typographyScale: scoped.typographyScale,
        density: scoped.density,
        fontFamily: scoped.fontFamily,
        allowUserOverride: scoped.allowUserOverride,
      ),
      hostBrightness: scoped.brightness,
      hostTokens: Theme.of(context).extension<GrassBagTokens>(),
      hostGlassTier: forceSolid ? GrassBagGlassTier.solid : scoped.glassTier,
      highContrast: scoped.highContrast || mqHighContrast,
      reduceTransparency: scoped.reduceTransparency || forceSolid,
      solidTier: forceSolid,
      reduceMotion: scoped.reduceMotion || mqReduceMotion,
    );
  }

  final hostTokens = Theme.of(context).extension<GrassBagTokens>();
  final themeBrightness = Theme.of(context).brightness;
  final brightness = hostTokens != null
      ? (hostTokens.isDark ? Brightness.dark : Brightness.light)
      : themeBrightness;

  return MiniAppThemeResolver.resolve(
    hostBrightness: brightness,
    hostTokens: hostTokens,
    hostGlassTier: effectiveTier,
    highContrast: mqHighContrast,
    reduceTransparency: forceSolid,
    solidTier: forceSolid,
    reduceMotion: mqReduceMotion,
  );
}

/// Returns `true` when floating navigation chrome may render real hardware
/// Liquid Glass translucency under the resolved theme & accessibility state.
///
/// When [floatingChrome] is `true` (default for Dock TabBar, top navigation
/// capsules, FloatingActionBar, interactive sheets, toasts, and floating
/// controls), real optical Liquid Glass stays active across `editorial`,
/// `minimalFlat`, and `solidNative` content presets while still honoring
/// mandatory accessibility & thermal guardrails (`highContrast`,
/// `reduceTransparency`, `tier == GrassBagGlassTier.solid`).
bool miniAppShellUsesBackdropGlass(
  MiniAppThemeData theme, {
  GrassBagGlassTier? tier,
  bool floatingChrome = true,
}) {
  if (tier == GrassBagGlassTier.solid) return false;
  if (theme.highContrast || theme.reduceTransparency) return false;
  if (floatingChrome) {
    return theme.floatingGlassTier != GrassBagGlassTier.solid;
  }
  if (theme.glassTier == GrassBagGlassTier.solid) return false;
  return theme.surface.useBackdropBlur && theme.surface.glassBlur > 0.0;
}

/// Resolves the effective [GrassBagGlassTier] for Mini-App floating chrome,
/// combining explicit [tier], [MiniAppThemeData.floatingGlassTier], and
/// mandatory accessibility/thermal guardrails.
GrassBagGlassTier resolveMiniAppFloatingGlassTier(
  MiniAppThemeData theme, {
  GrassBagGlassTier? tier,
  bool floatingChrome = true,
}) {
  if (!miniAppShellUsesBackdropGlass(
    theme,
    tier: tier,
    floatingChrome: floatingChrome,
  )) {
    return GrassBagGlassTier.solid;
  }
  if (tier == GrassBagGlassTier.frosted ||
      theme.floatingGlassTier == GrassBagGlassTier.frosted ||
      (!floatingChrome && theme.surfaceStyle == MiniAppSurfaceStyle.frosted)) {
    return GrassBagGlassTier.frosted;
  }
  return GrassBagGlassTier.liquid;
}

/// Computes a clean, neutral translucent floating glass fill tint for nav
/// capsules, TabBars, sheets, and dialogs so underlying imagery refracts
/// cleanly without turning muddy or opaque.
Color miniAppShellGlassTint(
  MiniAppThemeData theme, {
  double lightAlphaScale = 0.74,
  double darkAlphaScale = 0.74,
  double minAlpha = 0.44,
  double maxAlpha = 0.78,
}) {
  if (!theme.surface.useBackdropBlur ||
      theme.highContrast ||
      theme.reduceTransparency) {
    return theme.colors.surfaceSolid;
  }
  final baseAlpha = theme.surface.glassOpacity;
  if (theme.isDark) {
    final alpha = (baseAlpha * darkAlphaScale).clamp(minAlpha, maxAlpha);
    return Color.lerp(theme.colors.surfaceSolid, Colors.white, 0.08)!
        .withValues(alpha: alpha);
  }
  final alpha = (baseAlpha * lightAlphaScale).clamp(minAlpha, maxAlpha);
  return Colors.white.withValues(alpha: alpha);
}

/// Apple iOS 26/27 optical crystal Liquid Glass floating surface powered by
/// GrassBag's authentic hardware [GrassBagGlass] optical engine
/// (Android Impeller Vulkan `KyantLiquidGlass` curved SDF refraction,
/// Web `GrassBagWebLiquidGlass`, and iOS/macOS paraxial `LiquidGlassLayer`).
///
/// Gracefully degrades to crisp solid/outlined surfaces under `highContrast`,
/// `reduceTransparency`, and `GrassBagGlassTier.solid`.
class ScriptingIos27GlassSurface extends StatelessWidget {
  const ScriptingIos27GlassSurface({
    super.key,
    required this.child,
    this.theme,
    this.tier = GrassBagGlassTier.liquid,
    this.borderRadius,
    this.isPill = false,
    this.isCircle = false,
    this.blurSigma = 24.0,
    this.lightTopAlpha = 0.68,
    this.lightBottomAlpha = 0.50,
    this.darkTopAlpha = 0.58,
    this.darkBottomAlpha = 0.46,
    this.tintColor,
    this.elevatedShadow = true,
    this.useBackdropFilter = true,
    this.clearGlass = true,
    this.useSheetSettings = false,
    this.isDialog = false,
    this.interactiveGlow = false,
    this.floatingChrome = true,
    this.padding,
    this.width,
    this.height,
    this.alignment,
  });

  final Widget child;
  final MiniAppThemeData? theme;
  final GrassBagGlassTier tier;
  final BorderRadius? borderRadius;
  final bool isPill;
  final bool isCircle;
  final double blurSigma;
  final double lightTopAlpha;
  final double lightBottomAlpha;
  final double darkTopAlpha;
  final double darkBottomAlpha;
  final Color? tintColor;
  final bool elevatedShadow;
  final bool useBackdropFilter;
  final bool clearGlass;
  final bool useSheetSettings;
  final bool isDialog;
  final bool interactiveGlow;
  final bool floatingChrome;
  final EdgeInsetsGeometry? padding;
  final double? width;
  final double? height;
  final AlignmentGeometry? alignment;

  @override
  Widget build(BuildContext context) {
    final resolvedTheme = theme ?? resolveMiniAppShellTheme(context, tier: tier);
    final effectiveTier = resolveMiniAppFloatingGlassTier(
      resolvedTheme,
      tier: tier,
      floatingChrome: floatingChrome,
    );
    final usesGlass =
        effectiveTier != GrassBagGlassTier.solid && useBackdropFilter;
    final effectiveRadius = borderRadius ??
        BorderRadius.circular(isPill ? 999.0 : resolvedTheme.radii.lg);

    final Widget paddedChild = (padding != null ||
            width != null ||
            height != null ||
            alignment != null)
        ? Container(
            width: width,
            height: height,
            padding: padding,
            alignment: alignment,
            child: child,
          )
        : child;

    ShapeBorder buildShape(BorderSide side) {
      if (isCircle) return CircleBorder(side: side);
      if (isPill) return StadiumBorder(side: side);
      return RoundedSuperellipseBorder(
        borderRadius: effectiveRadius,
        side: side,
      );
    }

    Widget clipShape(Widget inner) {
      if (isCircle) return ClipOval(child: inner);
      return ClipRSuperellipse(
        borderRadius: effectiveRadius,
        child: inner,
      );
    }

    if (!usesGlass) {
      final side = BorderSide(
        color: resolvedTheme.highContrast
            ? resolvedTheme.colors.borderStrong
            : (resolvedTheme.isDark
                ? Colors.white.withValues(alpha: 0.14)
                : resolvedTheme.colors.border),
        width: resolvedTheme.highContrast
            ? resolvedTheme.surface.borderWidth
            : 0.75,
      );
      final solidColor = tintColor != null
          ? Color.alphaBlend(tintColor!, resolvedTheme.colors.surfaceSolid)
          : resolvedTheme.colors.surfaceSolid;
      final solidShadows = elevatedShadow &&
              !resolvedTheme.highContrast &&
              !resolvedTheme.reduceTransparency &&
              !resolvedTheme.isDark
          ? [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.045),
                blurRadius: 12.0,
                offset: const Offset(0, 3.0),
              ),
            ]
          : null;

      return DecoratedBox(
        decoration: ShapeDecoration(
          color: solidColor,
          shape: buildShape(side),
          shadows: solidShadows,
        ),
        child: clipShape(paddedChild),
      );
    }

    final scalarRadius = isPill
        ? 999.0
        : math.max(
            math.max(effectiveRadius.topLeft.x, effectiveRadius.topRight.x),
            math.max(effectiveRadius.bottomLeft.x, effectiveRadius.bottomRight.x),
          );

    return GrassBagGlass(
      tier: effectiveTier,
      borderRadius: scalarRadius,
      isOval: isCircle,
      elevated: elevatedShadow && !clearGlass,
      useSheetSettings: useSheetSettings,
      clearGlass: clearGlass && !useSheetSettings && !isDialog,
      isDialog: isDialog,
      interactiveGlow: interactiveGlow,
      width: width,
      height: height,
      padding: padding,
      alignment: alignment,
      tintColor: tintColor,
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}

/// Independent Apple iOS 27 floating circular Liquid Glass action button
/// powered directly by GrassBag's authentic [GrassBagGlassCircleButton].
class ScriptingIos27GlassCircleButton extends StatelessWidget {
  const ScriptingIos27GlassCircleButton({
    super.key,
    required this.icon,
    required this.onTap,
    this.size = 38.0,
    this.iconSize = 17.5,
    this.iconColor,
    this.tooltip,
    this.tier = GrassBagGlassTier.liquid,
    this.theme,
  });

  final IconData icon;
  final VoidCallback? onTap;
  final double size;
  final double iconSize;
  final Color? iconColor;
  final String? tooltip;
  final GrassBagGlassTier tier;
  final MiniAppThemeData? theme;

  @override
  Widget build(BuildContext context) {
    final resolvedTheme = theme ?? resolveMiniAppShellTheme(context, tier: tier);
    final effectiveTier = resolveMiniAppFloatingGlassTier(
      resolvedTheme,
      tier: tier,
    );
    final fg = iconColor ?? resolvedTheme.colors.text;

    if (onTap == null) {
      Widget disabledVisual = ScriptingIos27GlassSurface(
        theme: resolvedTheme,
        tier: effectiveTier,
        isCircle: true,
        width: size,
        height: size,
        alignment: Alignment.center,
        clearGlass: true,
        child: Icon(icon, size: iconSize, color: fg),
      );
      if (tooltip != null && tooltip!.trim().isNotEmpty) {
        disabledVisual = Tooltip(message: tooltip!.trim(), child: disabledVisual);
      }
      return Opacity(opacity: 0.48, child: disabledVisual);
    }

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GrassBagGlassCircleButton(
        icon: icon,
        tier: effectiveTier,
        onTap: onTap!,
        tooltip: tooltip?.trim().isNotEmpty == true ? tooltip!.trim() : null,
        iconColor: fg,
        size: size,
        iconSize: iconSize,
        clearGlass: true,
      ),
    );
  }
}

/// Apple iOS 27 optical Liquid Glass Segmented Control powered directly by
/// GrassBag's authentic [GrassBagSegmentedControl] (`KyantLiquidSegmentedControl`
/// on Android Impeller Vulkan, `GrassBagWebLiquidSegmentedControl` on Web, and
/// `GlassSegmentedControl` on iOS/macOS) with damped spring physics and live
/// magnifying water-droplet refraction.
class ScriptingIos27SegmentedControl extends StatelessWidget {
  const ScriptingIos27SegmentedControl({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
    this.height = 38.0,
    this.tier = GrassBagGlassTier.liquid,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final double height;
  final GrassBagGlassTier tier;

  @override
  Widget build(BuildContext context) {
    if (labels.isEmpty) return const SizedBox.shrink();
    final theme = resolveMiniAppShellTheme(context, tier: tier);
    final effectiveTier = resolveMiniAppFloatingGlassTier(theme, tier: tier);
    final safeIdx = selectedIndex.clamp(0, labels.length - 1);

    return GbMiniAppAvoidanceRegion(
      weight: 3.2,
      label: 'segmented_control',
      child: KeyedSubtree(
        key: const ValueKey('scripting-ios27-segmented-control'),
        child: GrassBagSegmentedControl(
          labels: labels,
          selectedIndex: safeIdx,
          onSelected: onSelected,
          tier: effectiveTier,
          height: height.clamp(34.0, 44.0),
        ),
      ),
    );
  }
}

// =============================================================================
// 1. ScriptingCollapsibleNavBar (Apple iOS 26/27 Floating Liquid Glass Header)
// =============================================================================

/// Display mode for [ScriptingCollapsibleNavBar].
enum ScriptingNavTitleDisplayMode {
  automatic,
  large,
  inline;

  static ScriptingNavTitleDisplayMode parse(Object? raw) {
    final key = raw?.toString().trim().toLowerCase() ?? '';
    return switch (key) {
      'inline' || 'compact' || 'small' => ScriptingNavTitleDisplayMode.inline,
      'large' || 'expanded' => ScriptingNavTitleDisplayMode.large,
      _ => ScriptingNavTitleDisplayMode.automatic,
    };
  }
}

/// Independent App-grade collapsible iOS 26/27 Liquid Glass navigation header.
///
/// Listens to descendant vertical [ScrollNotification]s and transitions smoothly
/// across `0 -> 40pt`:
/// - Expanded top state (`offset <= 0`): open `28pt w700` Large Title sitting
///   directly on the airy canvas with zero opaque header bar and zero hard cut.
/// - Scrolled collapsed state (`offset >= 40`): whisper-soft pure-alpha top
///   ambient fade scrim + **floating Liquid Glass title capsule** (`17pt w600`)
///   + **independent floating Liquid Glass circular/pill leading & trailing
///   action buttons** (`BackdropFilter` + crisp `0.6px` optical rim, zero 45°
///   diagonal slash, zero full-width hard bottom border).
class ScriptingCollapsibleNavBar extends StatefulWidget {
  const ScriptingCollapsibleNavBar({
    super.key,
    this.title,
    this.displayMode = ScriptingNavTitleDisplayMode.automatic,
    this.leading = const <Widget>[],
    this.trailing = const <Widget>[],
    this.principal,
    this.searchBar,
    this.bottomBar,
    this.child,
    this.bodyBuilder,
    this.tier = GrassBagGlassTier.liquid,
    this.reserveHostCapsuleSlot = false,
    this.translucentOverBackdrop = false,
    this.hasNavBar = true,
    this.bounded = true,
    this.extendBodyBehindBar = true,
    this.initialScrollOffset = 0.0,
    this.onScrollCollapseChanged,
  }) : assert(
          child != null || bodyBuilder != null,
          'Either child or bodyBuilder must be provided.',
        );

  final String? title;
  final ScriptingNavTitleDisplayMode displayMode;
  final List<Widget> leading;
  final List<Widget> trailing;
  final Widget? principal;
  final Widget? searchBar;
  final Widget? bottomBar;
  final Widget? child;
  final Widget Function(BuildContext context, double topBarHeight)? bodyBuilder;
  final GrassBagGlassTier tier;
  final bool reserveHostCapsuleSlot;
  final bool translucentOverBackdrop;
  final bool hasNavBar;
  final bool bounded;
  final bool extendBodyBehindBar;
  final double initialScrollOffset;
  final ValueChanged<double>? onScrollCollapseChanged;

  /// Scroll distance (in logical pixels) over which the Large Title collapses
  /// into the floating Liquid Glass inline capsule.
  static const double kCollapseThreshold = 40.0;

  @override
  State<ScriptingCollapsibleNavBar> createState() =>
      _ScriptingCollapsibleNavBarState();
}

class _ScriptingCollapsibleNavBarState
    extends State<ScriptingCollapsibleNavBar> {
  late double _scrollOffset;

  @override
  void initState() {
    super.initState();
    _scrollOffset = math.max(0.0, widget.initialScrollOffset);
  }

  @override
  void didUpdateWidget(covariant ScriptingCollapsibleNavBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialScrollOffset != widget.initialScrollOffset &&
        _scrollOffset == oldWidget.initialScrollOffset) {
      _scrollOffset = math.max(0.0, widget.initialScrollOffset);
    }
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (notification.metrics.axis != Axis.vertical) return false;
    final nextOffset = math.max(0.0, notification.metrics.pixels);
    final prevProgress = _collapseForOffset(_scrollOffset);
    final nextProgress = _collapseForOffset(nextOffset);
    final progressChanged = (nextProgress - prevProgress).abs() >= 0.004;
    if (!progressChanged && (nextOffset - _scrollOffset).abs() < 1.0) {
      return false;
    }
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final curPrev = _collapseForOffset(_scrollOffset);
        final curNext = _collapseForOffset(nextOffset);
        final curChanged = (curNext - curPrev).abs() >= 0.004;
        if (!curChanged && (nextOffset - _scrollOffset).abs() < 1.0) return;
        setState(() => _scrollOffset = nextOffset);
        if (curChanged) {
          widget.onScrollCollapseChanged?.call(curNext);
        }
      });
      return false;
    }
    setState(() => _scrollOffset = nextOffset);
    if (progressChanged) {
      widget.onScrollCollapseChanged?.call(nextProgress);
    }
    return false;
  }

  double _collapseForOffset(double offset) {
    if (widget.displayMode == ScriptingNavTitleDisplayMode.inline) {
      return 1.0;
    }
    return (offset / ScriptingCollapsibleNavBar.kCollapseThreshold)
        .clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    final theme = resolveMiniAppShellTheme(context, tier: widget.tier);
    final mq = MediaQuery.of(context);
    final topInset = widget.bounded ? mq.padding.top : 0.0;
    final isMac = !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;
    final leftPad = (widget.bounded && isMac && topInset < 12) ? 78.0 : 16.0;
    final rightPad = widget.reserveHostCapsuleSlot ? 96.0 : 16.0;

    final trimmedTitle = widget.title?.trim() ?? '';
    final hasTitle = trimmedTitle.isNotEmpty;
    final hasLeading = widget.leading.isNotEmpty;
    final hasTrailing = widget.trailing.isNotEmpty;
    final hasBarContent = widget.hasNavBar &&
        (hasTitle || hasLeading || hasTrailing || widget.principal != null);
    final hasSearch = widget.searchBar != null;

    final isInlineMode =
        widget.displayMode == ScriptingNavTitleDisplayMode.inline;
    final rawCollapse = _collapseForOffset(_scrollOffset);
    final collapse = theme.reduceMotion
        ? (rawCollapse >= 0.5 ? 1.0 : 0.0)
        : rawCollapse;

    final double chromeStrength;
    if (widget.translucentOverBackdrop) {
      chromeStrength = 0.0;
    } else if (isInlineMode) {
      chromeStrength = _scrollOffset > 2.0 ? 1.0 : 0.94;
    } else {
      chromeStrength = collapse;
    }

    final useTwoRowLarge = !isInlineMode &&
        hasTitle &&
        (hasLeading ||
            widget.trailing.length >= 2 ||
            (hasTrailing && trimmedTitle.length >= 5));

    const double topRowHeight = 44.0;
    const double largeTitleRowHeight = 46.0;
    final double topPad =
        widget.bounded ? (topInset + (isMac ? 10.0 : 8.0)) : 4.0;
    final double searchBlockHeight = hasSearch ? 46.0 : 0.0;
    final double expandedHeight = !hasBarContent && !hasSearch
        ? topInset
        : topPad +
            (hasBarContent
                ? (isInlineMode
                    ? topRowHeight + 10.0
                    : (useTwoRowLarge
                        ? topRowHeight + largeTitleRowHeight + 12.0
                        : largeTitleRowHeight + 12.0))
                : 0.0) +
            searchBlockHeight;

    final Widget? navBarWidget = (hasBarContent || hasSearch)
        ? _buildFloatingHeaderChrome(
            context: context,
            theme: theme,
            leftPad: leftPad,
            rightPad: rightPad,
            topPad: topPad,
            title: trimmedTitle,
            hasTitle: hasTitle,
            hasLeading: hasLeading,
            hasTrailing: hasTrailing,
            hasBarContent: hasBarContent,
            isInlineMode: isInlineMode,
            useTwoRowLarge: useTwoRowLarge,
            collapse: collapse,
            chromeStrength: chromeStrength,
          )
        : null;

    Widget buildBody(double reservedTop) {
      if (widget.bodyBuilder != null) {
        return widget.bodyBuilder!(context, reservedTop);
      }
      return widget.child!;
    }

    if (!widget.bounded) {
      return NotificationListener<ScrollNotification>(
        onNotification: _handleScrollNotification,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (navBarWidget != null) navBarWidget,
            buildBody(0.0),
            if (widget.bottomBar != null) widget.bottomBar!,
          ],
        ),
      );
    }

    if (!widget.extendBodyBehindBar || navBarWidget == null) {
      return NotificationListener<ScrollNotification>(
        onNotification: _handleScrollNotification,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (navBarWidget != null) navBarWidget,
            Expanded(child: buildBody(0.0)),
            if (widget.bottomBar != null) widget.bottomBar!,
          ],
        ),
      );
    }

    // Full-bleed iOS 27 scroll-behind-floating-glass layout: content flows right
    // behind the feathered ambient top fade and floating glass capsules.
    final injectedPadding = mq.padding.copyWith(top: expandedHeight);
    final Widget bodyWithInsets = MediaQuery(
      data: mq.copyWith(padding: injectedPadding),
      child: buildBody(expandedHeight),
    );

    return NotificationListener<ScrollNotification>(
      onNotification: _handleScrollNotification,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: [
                Positioned.fill(child: bodyWithInsets),
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: navBarWidget,
                ),
              ],
            ),
          ),
          if (widget.bottomBar != null) widget.bottomBar!,
        ],
      ),
    );
  }

  Widget _buildFloatingHeaderChrome({
    required BuildContext context,
    required MiniAppThemeData theme,
    required double leftPad,
    required double rightPad,
    required double topPad,
    required String title,
    required bool hasTitle,
    required bool hasLeading,
    required bool hasTrailing,
    required bool hasBarContent,
    required bool isInlineMode,
    required bool useTwoRowLarge,
    required double collapse,
    required double chromeStrength,
  }) {
    final scale = theme.typography.scale;
    final fontFamily = theme.typography.fontFamilyName;

    final inlineOpacity = isInlineMode
        ? 1.0
        : ((collapse - 0.30) / 0.70).clamp(0.0, 1.0);
    final largeOpacity = isInlineMode
        ? 0.0
        : (1.0 - (collapse * 1.40)).clamp(0.0, 1.0);
    final largeFactor = isInlineMode ? 0.0 : (1.0 - collapse).clamp(0.0, 1.0);

    final leadingRow = hasLeading
        ? GbMiniAppAvoidanceRegion(
            weight: 3.8,
            label: 'nav_leading',
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < widget.leading.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  widget.leading[i],
                ],
              ],
            ),
          )
        : null;

    final trailingRow = hasTrailing
        ? GbMiniAppAvoidanceRegion(
            weight: 4.4,
            label: 'nav_trailing',
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < widget.trailing.length; i++) ...[
                  if (i > 0) const SizedBox(width: 8),
                  widget.trailing[i],
                ],
              ],
            ),
          )
        : null;

    final inlineTitleStyle = TextStyle(
      fontSize: 17.0 * scale,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.41,
      height: 22.0 / 17.0,
      fontFamily: fontFamily,
      color: theme.colors.text,
    );

    final largeTitleStyle = TextStyle(
      fontSize: 34.0 * scale,
      fontWeight: FontWeight.w700,
      letterSpacing: 0.37,
      height: 41.0 / 34.0,
      fontFamily: fontFamily,
      color: theme.colors.text,
    );

    // Floating iOS 26/27 Liquid Glass Title Capsule when scrolled / inline!
    Widget buildInlineTitleIsland() {
      if (widget.principal != null) {
        return GbMiniAppAvoidanceRegion(
          weight: 3.2,
          label: 'nav_principal',
          child: widget.principal!,
        );
      }
      if (!hasTitle || inlineOpacity <= 0.02) return const SizedBox.shrink();

      final titleText = Text(
        title,
        key: inlineOpacity > 0.5
            ? const ValueKey('scripting-collapsible-nav-inline-title')
            : null,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: inlineTitleStyle,
      );

      final Widget island = chromeStrength > 0.08
          ? ScriptingIos27GlassSurface(
              key: const ValueKey('scripting-collapsible-nav-title-capsule'),
              theme: theme,
              tier: widget.tier,
              isPill: true,
              height: 38.0,
              clearGlass: false,
              interactiveGlow: true,
              padding: const EdgeInsets.symmetric(horizontal: 18.0),
              alignment: Alignment.center,
              child: titleText,
            )
          : titleText;

      final easedInline = theme.reduceMotion
          ? inlineOpacity
          : Curves.easeOut.transform(inlineOpacity);
      final inlineScale = theme.reduceMotion
          ? 1.0
          : ui.lerpDouble(0.95, 1.0, easedInline)!;

      return Opacity(
        opacity: easedInline,
        child: Transform.scale(
          scale: inlineScale,
          child: GbMiniAppAvoidanceRegion(
            weight: 3.0,
            label: 'nav_title',
            child: island,
          ),
        ),
      );
    }

    final bool showTopCompactRow =
        isInlineMode || useTwoRowLarge || collapse > 0.12 || hasLeading;

    final Widget headerContent = Padding(
      padding: EdgeInsets.fromLTRB(
        leftPad,
        topPad,
        rightPad,
        hasBarContent ? (isInlineMode ? 10.0 : ui.lerpDouble(10.0, 12.0, collapse)!) : 4.0,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (hasBarContent) ...[
            if (showTopCompactRow)
              SizedBox(
                height: 44.0,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    if (leadingRow != null)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: leadingRow,
                      ),
                    Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: (hasLeading || hasTrailing) ? 58.0 : 8.0,
                      ),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: buildInlineTitleIsland(),
                      ),
                    ),
                    if (trailingRow != null)
                      Align(
                        alignment: Alignment.centerRight,
                        child: trailingRow,
                      ),
                  ],
                ),
              ),
            if (!isInlineMode && hasTitle && largeFactor > 0.01)
              ClipRect(
                child: Align(
                  alignment: Alignment.bottomLeft,
                  heightFactor: largeFactor,
                  child: Opacity(
                    opacity: largeOpacity,
                    child: Transform.translate(
                      offset: Offset(
                        0,
                        theme.reduceMotion ? 0.0 : -6.0 * collapse,
                      ),
                      child: Padding(
                        padding: EdgeInsets.only(
                          top: showTopCompactRow ? 4.0 : 0.0,
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Expanded(
                              child: Align(
                                alignment: Alignment.centerLeft,
                                child: GbMiniAppAvoidanceRegion(
                                  weight: 3.0,
                                  label: 'nav_title',
                                  child: Text(
                                    title,
                                    key: largeOpacity > 0.5
                                        ? const ValueKey(
                                            'scripting-collapsible-nav-large-title',
                                          )
                                        : null,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: largeTitleStyle,
                                  ),
                                ),
                              ),
                            ),
                            if (!showTopCompactRow && trailingRow != null) ...[
                              const SizedBox(width: 8),
                              trailingRow,
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
          if (widget.searchBar != null)
            Padding(
              padding: EdgeInsets.only(top: hasBarContent ? 8.0 : 0.0),
              child: GbMiniAppAvoidanceRegion(
                weight: 2.5,
                label: 'nav_search',
                child: widget.searchBar!,
              ),
            ),
        ],
      ),
    );

    if (chromeStrength <= 0.02) {
      return KeyedSubtree(
        key: const ValueKey('scripting-collapsible-nav-bar'),
        child: headerContent,
      );
    }

    // Whisper-soft top pure-alpha fade scrim (ZERO full-width hard bottom cut
    // line!) so scrolling cards glide smoothly underneath the floating optical
    // title capsule and independent circular action buttons.
    final Color scrimBase = theme.colors.backgroundTop;
    final double topScrimAlpha =
        (theme.isDark ? 0.68 : 0.72) * chromeStrength;
    final double midScrimAlpha =
        (theme.isDark ? 0.34 : 0.36) * chromeStrength;

    return Container(
      key: const ValueKey('scripting-collapsible-nav-bar'),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          stops: const [0.0, 0.58, 1.0],
          colors: [
            scrimBase.withValues(alpha: topScrimAlpha),
            scrimBase.withValues(alpha: midScrimAlpha),
            scrimBase.withValues(alpha: 0.0),
          ],
        ),
      ),
      child: headerContent,
    );
  }
}

// =============================================================================
// 2. ScriptingNestedNavHost
// =============================================================================

/// Declarative pushed route entry for [ScriptingNestedNavHost].
@immutable
class ScriptingNavEntry {
  const ScriptingNavEntry({
    required this.id,
    required this.title,
    required this.builder,
  });

  final String id;
  final String title;
  final WidgetBuilder builder;
}

/// Native-feeling iOS nested navigation stack host for GrassBag Mini-Apps.
///
/// Replaces synchronous widget swapping with a real nested [Navigator] driven by
/// declarative [entries]:
/// - Smooth Cupertino right-in / left-out spring transitions (`260ms` / `220ms`)
/// - Interactive left-edge swipe-back gesture on every pushed page
/// - Full state & scroll position preservation on root and intermediate pages
/// - Floating Liquid Glass breadcrumb back pill displaying the previous title.
class ScriptingNestedNavHost extends StatefulWidget {
  const ScriptingNestedNavHost({
    super.key,
    required this.rootBuilder,
    required this.entries,
    required this.onPop,
    this.rootTitle = '返回',
    this.tier = GrassBagGlassTier.liquid,
    this.reserveHostCapsuleSlot = false,
  });

  final WidgetBuilder rootBuilder;
  final List<ScriptingNavEntry> entries;
  final VoidCallback onPop;
  final String rootTitle;
  final GrassBagGlassTier tier;
  final bool reserveHostCapsuleSlot;

  @override
  State<ScriptingNestedNavHost> createState() => _ScriptingNestedNavHostState();
}

class _ScriptingNestedNavHostState extends State<ScriptingNestedNavHost> {
  final GlobalKey<NavigatorState> _navKey = GlobalKey<NavigatorState>();

  String _breadcrumbForIndex(int index) {
    final raw = index == 0 ? widget.rootTitle : widget.entries[index - 1].title;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '返回';
    return trimmed.length > 8 ? '${trimmed.substring(0, 8)}…' : trimmed;
  }

  void _handleDidRemovePage(Page<Object?> page) {
    final key = page.key;
    if (key is! ValueKey<String>) return;
    const prefix = 'scripting-nav-entry-';
    if (!key.value.startsWith(prefix)) return;
    final removedId = key.value.substring(prefix.length);
    if (widget.entries.any((e) => e.id == removedId)) {
      widget.onPop();
    }
  }

  Widget _buildBreadcrumbBackButton(
    BuildContext context,
    MiniAppThemeData theme,
    String previousTitle,
  ) {
    final effectiveTier = resolveMiniAppFloatingGlassTier(
      theme,
      tier: widget.tier,
    );
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GrassBagGlassPillButton(
        key: const ValueKey('scripting-nav-breadcrumb-back'),
        tier: effectiveTier,
        height: 38.0,
        borderRadius: 999.0,
        clearGlass: false,
        padding: const EdgeInsets.only(left: 10.0, right: 14.0),
        onTap: widget.onPop,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              CupertinoIcons.chevron_back,
              size: 18,
              color: theme.colors.primary,
            ),
            const SizedBox(width: 2),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 108),
              child: Text(
                previousTitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15.5 * theme.typography.scale,
                  fontWeight: FontWeight.w500,
                  letterSpacing: -0.24,
                  fontFamily: theme.typography.fontFamilyName,
                  color: theme.colors.primary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPushedPageScaffold(
    BuildContext context,
    ScriptingNavEntry entry,
    int index, {
    required bool bounded,
  }) {
    final theme = resolveMiniAppShellTheme(context, tier: widget.tier);
    final breadcrumb = _breadcrumbForIndex(index);
    final backBtn = _buildBreadcrumbBackButton(context, theme, breadcrumb);
    return DecoratedBox(
      decoration: BoxDecoration(color: theme.colors.background),
      child: ScriptingCollapsibleNavBar(
        title: entry.title,
        displayMode: ScriptingNavTitleDisplayMode.inline,
        leading: [backBtn],
        tier: widget.tier,
        bounded: bounded,
        extendBodyBehindBar: bounded,
        reserveHostCapsuleSlot: widget.reserveHostCapsuleSlot,
        bodyBuilder: bounded
            ? (scrollCtx, topReserved) => SingleChildScrollView(
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  physics: const BouncingScrollPhysics(
                    parent: AlwaysScrollableScrollPhysics(),
                  ),
                  padding: EdgeInsets.only(
                    top: topReserved + 4.0,
                    bottom: 28.0 + MediaQuery.paddingOf(scrollCtx).bottom,
                  ),
                  child: Builder(builder: entry.builder),
                )
            : null,
        child: bounded ? null : Builder(builder: entry.builder),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (ctx, box) {
        if (!box.hasBoundedHeight) {
          if (widget.entries.isEmpty) {
            return Builder(builder: widget.rootBuilder);
          }
          final topIdx = widget.entries.length - 1;
          return _buildPushedPageScaffold(
            ctx,
            widget.entries[topIdx],
            topIdx,
            bounded: false,
          );
        }

        final pages = <Page<void>>[
          _ScriptingNavPage(
            key: const ValueKey<String>('scripting-nav-root'),
            title: widget.rootTitle,
            child: Builder(builder: widget.rootBuilder),
          ),
          for (var i = 0; i < widget.entries.length; i++)
            _ScriptingNavPage(
              key: ValueKey<String>(
                'scripting-nav-entry-${widget.entries[i].id}',
              ),
              title: widget.entries[i].title,
              child: Builder(
                builder: (pageCtx) => _buildPushedPageScaffold(
                  pageCtx,
                  widget.entries[i],
                  i,
                  bounded: true,
                ),
              ),
            ),
        ];

        return HeroControllerScope.none(
          child: Navigator(
            key: _navKey,
            pages: pages,
            onDidRemovePage: _handleDidRemovePage,
          ),
        );
      },
    );
  }
}

class _ScriptingNavPage extends Page<void> {
  const _ScriptingNavPage({
    required LocalKey super.key,
    required this.child,
    this.title,
  });

  final Widget child;
  final String? title;

  @override
  Route<void> createRoute(BuildContext context) {
    return _ScriptingInteractiveCupertinoRoute(page: this);
  }
}

class _ScriptingInteractiveCupertinoRoute extends CupertinoPageRoute<void> {
  _ScriptingInteractiveCupertinoRoute({
    required _ScriptingNavPage page,
  }) : super(
          settings: page,
          title: page.title,
          maintainState: true,
          builder: (context) => page.child,
        );

  _ScriptingNavPage get _page => settings as _ScriptingNavPage;

  @override
  Widget buildContent(BuildContext context) => _page.child;

  @override
  Duration get transitionDuration => const Duration(milliseconds: 260);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 220);

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final bounded = RepaintBoundary(child: child);
    final reduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    if (reduceMotion) {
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

// =============================================================================
// 3. ScriptingFloatingGlassTabBar (Apple iOS 26/27 Crystal Droplet Lens TabBar)
// =============================================================================

/// Visual presentation style for [ScriptingFloatingGlassTabBar].
enum ScriptingTabBarStyle {
  floating,
  docked,
  hidden;

  static ScriptingTabBarStyle parse(Object? raw) {
    final key = raw?.toString().trim().toLowerCase() ?? '';
    return switch (key) {
      'docked' || 'bottom' || 'classic' || 'bar' => ScriptingTabBarStyle.docked,
      'hidden' || 'none' || 'off' => ScriptingTabBarStyle.hidden,
      _ => ScriptingTabBarStyle.floating,
    };
  }
}

/// Tab descriptor for [ScriptingFloatingGlassTabBar].
@immutable
class ScriptingTabBarItem {
  const ScriptingTabBarItem({
    required this.label,
    required this.icon,
    this.badge,
    this.semanticsLabel,
  });

  final String label;
  final IconData icon;
  final String? badge;
  final String? semanticsLabel;
}

/// Independent App-grade Apple iOS 26/27 floating optical Liquid Glass Dock
/// TabBar powered by GrassBag's authentic hardware Liquid Glass engine
/// (`KyantInteractiveGlassSurface` / `KyantLiquidGlass` on Android Impeller
/// Vulkan, `GrassBagWebInteractiveGlassSurface` on Web, and `GrassBagGlass` /
/// `LiquidGlassLayer` on iOS/macOS) with [IndexedStack] subtree preservation.
///
/// - Outer Dock capsule: crystal-clear real curved-bevel SDF refraction,
///   Rec.709 vibrancy, soft top-edge Fresnel rim, and touch-following
///   optical glow floating directly over full-bleed scrollable tab content.
/// - Active tab droplet: driven by [KyantDampedDragController] with damped
///   spring glide, horizontal drag-to-scrub across tabs, velocity-coupled jelly
///   squash-and-stretch, resting nested zero-blur crystal lens, and lifted
///   7-band chromatic magnifying droplet refracting icons & labels live!
/// - Gracefully adapts to `docked`, `hidden`, `highContrast`,
///   `reduceTransparency`, `reduceMotion`, and `GrassBagGlassTier.solid`.
class ScriptingFloatingGlassTabBar extends StatefulWidget {
  const ScriptingFloatingGlassTabBar({
    super.key,
    required this.items,
    required this.children,
    required this.selectedIndex,
    required this.onSelected,
    this.style = ScriptingTabBarStyle.floating,
    this.accentColor,
    this.tier = GrassBagGlassTier.liquid,
  }) : assert(
          items.length == children.length,
          'items and children must have the same length.',
        );

  final List<ScriptingTabBarItem> items;
  final List<Widget> children;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final ScriptingTabBarStyle style;
  final Color? accentColor;
  final GrassBagGlassTier tier;

  /// Vertical clearance reserved at the bottom of scrollable tab panes in
  /// `floating` mode so the final item can scroll cleanly above the Dock.
  static const double kFloatingClearance = 88.0;

  @override
  State<ScriptingFloatingGlassTabBar> createState() =>
      _ScriptingFloatingGlassTabBarState();
}

class _ScriptingFloatingGlassTabBarState
    extends State<ScriptingFloatingGlassTabBar>
    with TickerProviderStateMixin {
  late final KyantDampedDragController _dragCtrl;
  bool _dragging = false;
  int? _lastHapticIdx;

  int get _maxIdx => math.max(0, widget.items.length - 1);

  @override
  void initState() {
    super.initState();
    final safeIdx = widget.items.isEmpty
        ? 0
        : widget.selectedIndex.clamp(0, _maxIdx);
    _dragCtrl = KyantDampedDragController(
      vsync: this,
      initialValue: safeIdx.toDouble(),
      minValue: 0.0,
      maxValue: _maxIdx.toDouble(),
      initialScale: 1.0,
      pressedScale: 1.09,
    );
  }

  @override
  void didUpdateWidget(covariant ScriptingFloatingGlassTabBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.items.isEmpty) return;
    final safeIdx = widget.selectedIndex.clamp(0, _maxIdx);
    final reduce = mounted && MediaQuery.disableAnimationsOf(context);
    if (oldWidget.items.length != widget.items.length) {
      _dragCtrl.updateRange(
        0.0,
        _maxIdx.toDouble(),
        safeIdx.toDouble(),
        reduceMotion: reduce,
      );
    } else if (!_dragging && oldWidget.selectedIndex != widget.selectedIndex) {
      _dragCtrl.animateToValue(safeIdx.toDouble(), reduceMotion: reduce);
    }
  }

  @override
  void dispose() {
    _dragCtrl.dispose();
    super.dispose();
  }

  bool _hasBadge(String? raw) {
    if (raw == null) return false;
    final trimmed = raw.trim();
    return trimmed.isNotEmpty && trimmed != '0' && trimmed != 'false';
  }

  KyantLiquidGlassStyle _dockOuterKyantStyle(
    MiniAppThemeData theme,
    double opticalStrength,
    bool reduceDispersion,
  ) {
    final s = opticalStrength.clamp(0.0, 1.0);
    final isDark = theme.isDark;
    // Calibrated Apple iOS 26/27 Regular+Refraction Hybrid Liquid Glass Dock:
    // - 16-tap hardware Vulkan diffusion keeps scrolling text behind the Dock
    //   silky and 100% legible (zero rainbow text-spaghetti!).
    // - Curved SDF bevel refraction + luminous rim bends underlying cards,
    //   progress bars, and ocean/emerald color fields visibly around the glass.
    final chromatic = reduceDispersion
        ? 0.0
        : (0.05 + 0.06 * s).clamp(0.0, 0.12);
    final surface = isDark
        ? Color.lerp(Colors.black, theme.colors.surfaceSolid, 0.55)!
            .withValues(alpha: 0.48)
        : Colors.white.withValues(alpha: 0.56);
    return KyantLiquidGlassStyle(
      regularSamples: reduceDispersion ? 8 : 16,
      diffusion: 0.45,
      blurRadius: 1.6,
      refractionHeight: 10.5 + 4.0 * s,
      refractionAmount: 18.0 + 10.0 * s,
      depthEffect: true,
      chromaticAberration: chromatic,
      brightness: !isDark ? 0.025 : 0.0,
      contrast: 1.02,
      saturation: isDark ? 1.32 : 1.38,
      surfaceColor: surface,
      highlightKind: KyantHighlightKind.defaultSpecular,
      highlightAlpha: isDark ? 0.42 : 0.64,
      highlightAngleDeg: -90.0,
      highlightFalloff: 1.8,
      highlightWidth: 0.72,
      highlightBlur: 0.35,
      ambientEdgeDarken: isDark ? 0.0 : 0.06,
      specularSheen: isDark ? 0.24 : 0.34,
      shadows: (isDark || theme.reduceTransparency || theme.highContrast)
          ? const <BoxShadow>[]
          : [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.06),
                blurRadius: 16.0,
                offset: const Offset(0, 4.0),
              ),
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.025),
                blurRadius: 4.0,
                offset: const Offset(0, 1.0),
              ),
            ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.items.isEmpty) return const SizedBox.shrink();

    final theme = resolveMiniAppShellTheme(context, tier: widget.tier);
    final activeIdx = widget.selectedIndex.clamp(0, widget.items.length - 1);
    final accent = widget.accentColor ??
        (theme.isDark ? theme.colors.primaryHi : theme.colors.primary);
    final mq = MediaQuery.of(context);
    final bottomSafe = mq.padding.bottom;

    if (widget.style == ScriptingTabBarStyle.hidden) {
      return IndexedStack(
        index: activeIdx,
        children: widget.children,
      );
    }

    if (widget.style == ScriptingTabBarStyle.docked) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: IndexedStack(
              index: activeIdx,
              children: widget.children,
            ),
          ),
          _buildDockedBar(context, theme, accent, activeIdx, bottomSafe),
        ],
      );
    }

    // Full-bleed iOS 26/27 Dock layout: tab content extends right behind the
    // floating optical Liquid Glass Dock so cards, charts, and colors refract
    // vividly through the curved glass bevel while bottom clearance ensures the
    // final scroll item can clear the Dock cleanly.
    final paneMediaQuery = mq.copyWith(
      padding: mq.padding.copyWith(
        bottom: bottomSafe + ScriptingFloatingGlassTabBar.kFloatingClearance,
      ),
    );

    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(
          child: MediaQuery(
            data: paneMediaQuery,
            child: IndexedStack(
              index: activeIdx,
              children: widget.children,
            ),
          ),
        ),
        Positioned(
          left: 18.0,
          right: 18.0,
          bottom: bottomSafe + 10.0,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460.0),
              child: GbMiniAppAvoidanceRegion(
                weight: 4.0,
                label: 'tab_bar',
                child: _buildFloatingDock(context, theme, accent, activeIdx),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildFloatingDock(
    BuildContext context,
    MiniAppThemeData theme,
    Color accent,
    int activeIdx,
  ) {
    final effectiveTier = resolveMiniAppFloatingGlassTier(
      theme,
      tier: widget.tier,
    );
    final usesGlass = effectiveTier != GrassBagGlassTier.solid;
    final opticalStrength = resolveAmbientGlassOpticalStrength(context);
    final reduceDispersion = GrassBagGlassConfig.shouldReduceKyantDispersion;
    final rowContent = _buildInteractiveDockRow(
      context: context,
      theme: theme,
      accent: accent,
      activeIdx: activeIdx,
      effectiveTier: effectiveTier,
      opticalStrength: opticalStrength,
      reduceDispersion: reduceDispersion,
      floating: true,
    );

    if (!usesGlass) {
      return KeyedSubtree(
        key: const ValueKey('scripting-floating-tab-bar'),
        child: ScriptingIos27GlassSurface(
          theme: theme,
          tier: GrassBagGlassTier.solid,
          isPill: true,
          height: 64.0,
          padding: const EdgeInsets.all(4.5),
          child: rowContent,
        ),
      );
    }

    if (GrassBagGlassConfig.useKyantLiquidEngine &&
        effectiveTier == GrassBagGlassTier.liquid) {
      return KeyedSubtree(
        key: const ValueKey('scripting-floating-tab-bar'),
        child: KyantInteractiveGlassSurface(
          style: _dockOuterKyantStyle(theme, opticalStrength, reduceDispersion),
          isCapsule: true,
          interactiveGlow: true,
          height: 64.0,
          padding: const EdgeInsets.all(4.5),
          clipBehavior: Clip.none,
          markAsGlassAncestor: false,
          child: rowContent,
        ),
      );
    }

    return KeyedSubtree(
      key: const ValueKey('scripting-floating-tab-bar'),
      child: GrassBagGlass(
        tier: effectiveTier,
        borderRadius: 999.0,
        clearGlass: true,
        elevated: false,
        interactiveGlow: true,
        height: 64.0,
        padding: const EdgeInsets.all(4.5),
        clipBehavior: Clip.none,
        child: rowContent,
      ),
    );
  }

  Widget _buildDockedBar(
    BuildContext context,
    MiniAppThemeData theme,
    Color accent,
    int activeIdx,
    double bottomSafe,
  ) {
    final effectiveTier = resolveMiniAppFloatingGlassTier(
      theme,
      tier: widget.tier,
    );
    final usesGlass = effectiveTier != GrassBagGlassTier.solid;
    final opticalStrength = resolveAmbientGlassOpticalStrength(context);
    final reduceDispersion = GrassBagGlassConfig.shouldReduceKyantDispersion;
    final pad = EdgeInsets.fromLTRB(
      8.0,
      6.0,
      8.0,
      math.max(8.0, bottomSafe + 4.0),
    );
    final inner = Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 640.0),
        child: _buildInteractiveDockRow(
          context: context,
          theme: theme,
          accent: accent,
          activeIdx: activeIdx,
          effectiveTier: effectiveTier,
          opticalStrength: opticalStrength,
          reduceDispersion: reduceDispersion,
          floating: false,
        ),
      ),
    );

    final borderSide = BorderSide(
      color: theme.highContrast
          ? theme.colors.borderStrong
          : theme.colors.border,
      width: theme.surface.borderWidth,
    );

    Widget bar;
    if (!usesGlass) {
      bar = Container(
        key: const ValueKey('scripting-docked-tab-bar'),
        padding: pad,
        decoration: BoxDecoration(
          color: theme.colors.surfaceSolid,
          border: Border(top: borderSide),
        ),
        child: inner,
      );
    } else {
      bar = GrassBagGlass(
        key: const ValueKey('scripting-docked-tab-bar'),
        tier: effectiveTier,
        borderRadius: 0.0,
        clearGlass: false,
        elevated: false,
        padding: pad,
        clipBehavior: Clip.antiAlias,
        child: inner,
      );
    }

    return GbMiniAppAvoidanceRegion(
      weight: 4.0,
      label: 'tab_bar',
      child: bar,
    );
  }

  Widget _buildInteractiveDockRow({
    required BuildContext context,
    required MiniAppThemeData theme,
    required Color accent,
    required int activeIdx,
    required GrassBagGlassTier effectiveTier,
    required double opticalStrength,
    required bool reduceDispersion,
    required bool floating,
  }) {
    final t = GrassBagTokens.of(context);
    final usesGlass = effectiveTier != GrassBagGlassTier.solid;
    final isLiquid = effectiveTier == GrassBagGlassTier.liquid;
    final isKyant = GrassBagGlassConfig.useKyantLiquidEngine && isLiquid;
    final isWebOptical =
        GrassBagGlassConfig.useWebOpticalLiquidEngine && isLiquid;
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final count = widget.items.length;
    final inactiveColor = usesGlass
        ? theme.colors.text.withValues(alpha: theme.isDark ? 0.80 : 0.72)
        : theme.colors.textSecondary;
    final badgeFg = MiniAppThemeColorUtils.accessibleOnColor(theme.colors.error);

    Widget buildStaticRestingLens(double restingAlpha) {
      if (floating && usesGlass && !theme.highContrast) {
        final fill = theme.isDark
            ? Colors.white.withValues(alpha: 0.14 * restingAlpha)
            : Colors.white.withValues(alpha: 0.68 * restingAlpha);
        final rim = BorderSide(
          color: theme.isDark
              ? Colors.white.withValues(alpha: 0.24 * restingAlpha)
              : Colors.white.withValues(alpha: 0.92 * restingAlpha),
          width: 0.6,
        );
        return DecoratedBox(
          decoration: ShapeDecoration(
            color: fill,
            shape: StadiumBorder(side: rim),
            shadows: theme.isDark
                ? null
                : [
                    BoxShadow(
                      color: Colors.black.withValues(
                        alpha: 0.045 * restingAlpha,
                      ),
                      blurRadius: 8.0,
                      offset: const Offset(0, 1.5),
                    ),
                  ],
          ),
        );
      }
      final solidPillFill = theme.highContrast
          ? accent.withValues(alpha: (theme.isDark ? 0.30 : 0.20) * restingAlpha)
          : accent.withValues(alpha: (theme.isDark ? 0.20 : 0.12) * restingAlpha);
      final solidPillBorder = theme.highContrast
          ? BorderSide(color: accent, width: 1.0)
          : BorderSide(
              color: accent.withValues(alpha: theme.isDark ? 0.26 : 0.16),
              width: 0.5,
            );
      return DecoratedBox(
        decoration: ShapeDecoration(
          color: solidPillFill,
          shape: floating
              ? StadiumBorder(side: solidPillBorder)
              : RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(14.0),
                  side: solidPillBorder,
                ),
        ),
      );
    }

    final tabsRow = Row(
      children: [
        for (var i = 0; i < count; i++)
          Expanded(
            child: Semantics(
              selected: i == activeIdx,
              button: true,
              label: widget.items[i].semanticsLabel ?? widget.items[i].label,
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GrassBagSpringTap(
                  key: ValueKey('scripting-tab-item-$i'),
                  pressedScale: 0.95,
                  haptic: true,
                  onTap: () {
                    final reduce = theme.reduceMotion ||
                        MediaQuery.disableAnimationsOf(context);
                    _dragCtrl.animateToValue(i.toDouble(), reduceMotion: reduce);
                    widget.onSelected(i);
                  },
                  child: Center(
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        vertical: floating ? 4.5 : 4.0,
                        horizontal: 4.0,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Stack(
                            clipBehavior: Clip.none,
                            children: [
                              Icon(
                                widget.items[i].icon,
                                size: floating ? 21.5 : 22.0,
                                color: i == activeIdx ? accent : inactiveColor,
                              ),
                              if (_hasBadge(widget.items[i].badge))
                                Positioned(
                                  right: -11,
                                  top: -3,
                                  child: Container(
                                    height: 15.5,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 4.5,
                                    ),
                                    constraints:
                                        const BoxConstraints(minWidth: 15.5),
                                    decoration: ShapeDecoration(
                                      color: theme.colors.error,
                                      shape: StadiumBorder(
                                        side: BorderSide(
                                          color: theme.isDark
                                              ? theme.colors.surfaceSolid
                                                  .withValues(alpha: 0.85)
                                              : Colors.white
                                                  .withValues(alpha: 0.92),
                                          width: 1.0,
                                        ),
                                      ),
                                    ),
                                    alignment: Alignment.center,
                                    child: Text(
                                      widget.items[i].badge!.trim(),
                                      style: TextStyle(
                                        fontSize: 9.0,
                                        fontWeight: FontWeight.w700,
                                        height: 1.0,
                                        fontFeatures: const [
                                          FontFeature.tabularFigures(),
                                        ],
                                        color: badgeFg,
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 2.5),
                          Text(
                            widget.items[i].label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10.5 * theme.typography.scale,
                              fontWeight: i == activeIdx
                                  ? FontWeight.w700
                                  : FontWeight.w500,
                              letterSpacing: -0.1,
                              fontFamily: theme.typography.fontFamilyName,
                              color: i == activeIdx ? accent : inactiveColor,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );

    return LayoutBuilder(
      builder: (ctx, box) {
        final totalW = box.maxWidth.isFinite ? box.maxWidth : 320.0;
        final itemWidth = totalW / count;
        final pillHeight = box.maxHeight.isFinite && box.maxHeight > 0
            ? box.maxHeight
            : (floating ? 55.0 : 48.0);

        double indexFromLocalDx(double dx) {
          final raw = (dx / itemWidth) - 0.5;
          final clamped = raw.clamp(0.0, _maxIdx.toDouble());
          return isRtl ? (_maxIdx - clamped) : clamped;
        }

        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onHorizontalDragStart: (details) {
            if (count <= 1) return;
            _dragging = true;
            _lastHapticIdx = activeIdx;
            final reduce =
                theme.reduceMotion || MediaQuery.disableAnimationsOf(ctx);
            _dragCtrl.press(reduceMotion: reduce);
            final nextVal = indexFromLocalDx(details.localPosition.dx);
            _dragCtrl.updateValue(nextVal, reduceMotion: reduce);
          },
          onHorizontalDragUpdate: (details) {
            if (!_dragging) return;
            final reduce =
                theme.reduceMotion || MediaQuery.disableAnimationsOf(ctx);
            final nextVal = indexFromLocalDx(details.localPosition.dx);
            final rounded = nextVal.round().clamp(0, count - 1);
            if (_lastHapticIdx != rounded) {
              _lastHapticIdx = rounded;
              HapticFeedback.selectionClick();
            }
            _dragCtrl.updateValue(nextVal, reduceMotion: reduce);
          },
          onHorizontalDragEnd: (details) {
            if (!_dragging) return;
            _dragging = false;
            _lastHapticIdx = null;
            final reduce =
                theme.reduceMotion || MediaQuery.disableAnimationsOf(ctx);
            final rawVx = details.primaryVelocity ?? 0.0;
            final vxSeg =
                itemWidth > 0 ? ((isRtl ? -rawVx : rawVx) / itemWidth) : 0.0;
            final projected =
                (_dragCtrl.targetValue + vxSeg * 0.06).round().clamp(0, count - 1);
            _dragCtrl.settleTo(
              projected.toDouble(),
              normalizedVelocity: vxSeg.clamp(-8.0, 8.0),
              reduceMotion: reduce,
            );
            if (projected != activeIdx) {
              widget.onSelected(projected);
            }
          },
          onHorizontalDragCancel: () {
            if (!_dragging) return;
            _dragging = false;
            _lastHapticIdx = null;
            final reduce =
                theme.reduceMotion || MediaQuery.disableAnimationsOf(ctx);
            _dragCtrl.settleTo(activeIdx.toDouble(), reduceMotion: reduce);
          },
          child: ListenableBuilder(
            listenable: _dragCtrl,
            child: tabsRow,
            builder: (context, rowChild) {
              final cur = _dragCtrl.value.clamp(-0.08, _maxIdx + 0.08);
              final visualCur = isRtl ? (_maxIdx - cur) : cur;
              final press = _dragCtrl.pressProgress;
              final velMag = (_dragCtrl.velocity.abs() / 6.0).clamp(0.0, 1.0);
              final sx = (_dragCtrl.scaleX /
                      (1.0 - (velMag * 0.16).clamp(0.0, 0.14)))
                  .clamp(0.95, 1.22);
              final sy = (_dragCtrl.scaleY *
                      (1.0 - (velMag * 0.10).clamp(0.0, 0.10)))
                  .clamp(0.90, 1.16);
              final restingAlpha = (1.0 - press * 0.85).clamp(0.0, 1.0);

              // Calm luminous iOS 26/27 resting droplet behind tab labels (zero
              // double-refraction over the outer Liquid Glass Dock!), while
              // Layer 3 below lifts into a real Kyant magnifying lens on press/drag.
              final Widget restingDroplet = buildStaticRestingLens(restingAlpha);

              return Stack(
                clipBehavior: Clip.none,
                children: [
                  if (restingAlpha > 0.01)
                    Positioned(
                      left: itemWidth * visualCur,
                      top: 0,
                      bottom: 0,
                      width: itemWidth,
                      child: IgnorePointer(
                        child: Transform(
                          alignment: Alignment.center,
                          transform: Matrix4.identity()
                            ..scaleByDouble(sx, sy, 1.0, 1.0),
                          child: restingDroplet,
                        ),
                      ),
                    ),
                  rowChild!,
                  if (floating && press > 0.005 && (isKyant || isWebOptical))
                    Positioned(
                      left: itemWidth * visualCur - 4.0 * press,
                      top: -3.0 * press,
                      width: itemWidth + 8.0 * press,
                      height: pillHeight + 6.0 * press,
                      child: IgnorePointer(
                        child: Transform(
                          alignment: Alignment.center,
                          transform: Matrix4.identity()
                            ..scaleByDouble(sx, sy, 1.0, 1.0),
                          child: isKyant
                              ? KyantLiquidGlass(
                                  style: KyantLiquidGlassStyle.liftedLens(
                                    t,
                                    pressProgress: press,
                                    baseRefractionHeight: 11.0,
                                    baseRefractionAmount: 20.0,
                                    opticalStrength: opticalStrength,
                                    reduceDispersion: reduceDispersion,
                                    meltWhiteSurface: false,
                                    highlightKind:
                                        KyantHighlightKind.defaultSpecular,
                                  ),
                                  isCapsule: true,
                                  markAsGlassAncestor: false,
                                  child: const SizedBox.expand(),
                                )
                              : GrassBagWebLiquidGlass(
                                  style: GrassBagWebGlassStyle.liftedLens(
                                    t,
                                    pressProgress: press,
                                    baseRefractionHeight: 11.0,
                                    baseRefractionAmount: 20.0,
                                    opticalStrength: opticalStrength,
                                    reduceDispersion: reduceDispersion,
                                    meltWhiteSurface: false,
                                    highlightKind:
                                        KyantHighlightKind.defaultSpecular,
                                  ),
                                  isCapsule: true,
                                  markAsGlassAncestor: false,
                                  child: const SizedBox.expand(),
                                ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        );
      },
    );
  }
}

// =============================================================================
// 4. ScriptingInteractiveSheet (Apple iOS 26/27 Multi-Detent Crystal Sheet)
// =============================================================================

/// Supported presentation detents for [ScriptingInteractiveSheet].
enum ScriptingSheetDetent {
  medium(0.52),
  large(0.90);

  const ScriptingSheetDetent(this.heightFraction);

  /// Fraction of viewport height occupied by this detent.
  final double heightFraction;

  static ScriptingSheetDetent? parseOrNull(Object? raw) {
    if (raw is ScriptingSheetDetent) return raw;
    if (raw is String) {
      final key = raw.trim().toLowerCase();
      return switch (key) {
        'medium' || 'half' || 'compact' || 'md' => ScriptingSheetDetent.medium,
        'large' || 'full' || 'tall' || 'lg' => ScriptingSheetDetent.large,
        _ => null,
      };
    }
    if (raw is Map) {
      final kind = raw['type'] ?? raw['detent'] ?? raw['name'];
      final byName = parseOrNull(kind);
      if (byName != null) return byName;
      final frac = raw['fraction'];
      if (frac is num) {
        return frac <= 0.68
            ? ScriptingSheetDetent.medium
            : ScriptingSheetDetent.large;
      }
    }
    return null;
  }

  /// Parses a list or single value of detents. Defaults to `[large]` when
  /// unspecified so existing sheets retain full-height modal geometry.
  static List<ScriptingSheetDetent> parseList(
    Object? raw, {
    List<ScriptingSheetDetent> fallback = const [ScriptingSheetDetent.large],
  }) {
    if (raw == null) return fallback;
    final out = <ScriptingSheetDetent>[];
    if (raw is List) {
      for (final item in raw) {
        final parsed = parseOrNull(item);
        if (parsed != null && !out.contains(parsed)) {
          out.add(parsed);
        }
      }
    } else {
      final parsed = parseOrNull(raw);
      if (parsed != null) out.add(parsed);
    }
    return out.isEmpty ? fallback : out;
  }
}

/// Multi-detent interactive damped half-modal Sheet & FullScreenCover with
/// Apple iOS 26/27 optical Liquid Glass translucency and depth-receded backdrop.
///
/// Features:
/// - Detents: `medium` (~52% height), `large` (~90% height), or `['medium', 'large']`
///   interactive vertical snap switching
/// - Refined grabber bar + live damped drag translation + threshold/velocity dismiss
/// - Underlying main page smoothly recedes (`scale: 0.95`, `16pt` top corners,
///   soft dark scrim), degrading cleanly to scrim-only under `reduceMotion`
/// - Optical crystal glass surface (`28pt` superellipse top corners, real
///   `BackdropFilter(sigmaX: 28, sigmaY: 28)`, uniform `0.65px` optical rim,
///   zero 45° diagonal slash) with open airy content padding (no box-in-box!).
class ScriptingInteractiveSheet extends StatefulWidget {
  const ScriptingInteractiveSheet({
    super.key,
    required this.backgroundChild,
    required this.sheetChild,
    this.isPresented = true,
    this.title,
    this.detents = const [ScriptingSheetDetent.large],
    this.initialDetent,
    this.fullScreenCover = false,
    this.onDismiss,
    this.onDetentChanged,
    this.tier = GrassBagGlassTier.liquid,
    this.bounded = true,
    this.overlayMode = false,
    this.showDragIndicator = true,
    this.interactiveDismissDisabled = false,
  });

  final Widget backgroundChild;
  final Widget sheetChild;
  final bool isPresented;
  final String? title;
  final List<ScriptingSheetDetent> detents;
  final ScriptingSheetDetent? initialDetent;
  final bool fullScreenCover;
  final VoidCallback? onDismiss;
  final ValueChanged<ScriptingSheetDetent>? onDetentChanged;
  final GrassBagGlassTier tier;
  final bool bounded;
  final bool overlayMode;
  final bool showDragIndicator;
  final bool interactiveDismissDisabled;

  @override
  State<ScriptingInteractiveSheet> createState() =>
      _ScriptingInteractiveSheetState();
}

class _ScriptingInteractiveSheetState extends State<ScriptingInteractiveSheet> {
  late ScriptingSheetDetent _activeDetent;
  double _dragDeltaY = 0.0;
  bool _isDragging = false;

  List<ScriptingSheetDetent> get _orderedDetents {
    final list = widget.detents.isEmpty
        ? const [ScriptingSheetDetent.large]
        : widget.detents.toSet().toList();
    list.sort((a, b) => a.heightFraction.compareTo(b.heightFraction));
    return list;
  }

  @override
  void initState() {
    super.initState();
    _activeDetent = _resolveInitialDetent();
  }

  @override
  void didUpdateWidget(covariant ScriptingInteractiveSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.isPresented && widget.isPresented) {
      _activeDetent = _resolveInitialDetent();
      _dragDeltaY = 0.0;
      _isDragging = false;
    } else if (oldWidget.isPresented && !widget.isPresented) {
      _dragDeltaY = 0.0;
      _isDragging = false;
    } else if (!_orderedDetents.contains(_activeDetent)) {
      _activeDetent = _resolveInitialDetent();
    }
  }

  ScriptingSheetDetent _resolveInitialDetent() {
    if (widget.initialDetent != null &&
        _orderedDetents.contains(widget.initialDetent)) {
      return widget.initialDetent!;
    }
    if (widget.detents.isNotEmpty) return widget.detents.first;
    return ScriptingSheetDetent.large;
  }

  void _handleDragStart(DragStartDetails details) {
    if (widget.fullScreenCover) return;
    setState(() => _isDragging = true);
  }

  void _handleDragUpdate(DragUpdateDetails details, double viewportHeight) {
    if (widget.fullScreenCover) return;
    final ordered = _orderedDetents;
    final canExpand = _activeDetent != ordered.last;
    final dy = details.delta.dy;

    setState(() {
      var next = _dragDeltaY + dy;
      if (next < 0) {
        if (canExpand) {
          final maxExpandDelta =
              (ordered.last.heightFraction - _activeDetent.heightFraction) *
                  viewportHeight;
          if (next.abs() > maxExpandDelta) {
            final overflow = next.abs() - maxExpandDelta;
            next = -(maxExpandDelta + overflow * 0.22);
          }
        } else {
          next = _dragDeltaY + dy * 0.22;
        }
      }
      if (next > 0 && widget.interactiveDismissDisabled && _activeDetent == ordered.first) {
        next = _dragDeltaY + dy * 0.18;
      }
      _dragDeltaY = next.clamp(-viewportHeight * 0.45, viewportHeight * 0.85);
    });
  }

  void _handleDragEnd(DragEndDetails details, double viewportHeight) {
    if (widget.fullScreenCover) return;
    final ordered = _orderedDetents;
    final velocityY = details.velocity.pixelsPerSecond.dy;
    final baseHeight = viewportHeight * _activeDetent.heightFraction;
    final canExpand = ordered.length > 1 && _activeDetent != ordered.last;
    final canCollapse = ordered.length > 1 && _activeDetent != ordered.first;

    if (canExpand && (_dragDeltaY < -44.0 || velocityY < -300.0)) {
      final next = ordered.last;
      HapticFeedback.selectionClick();
      setState(() {
        _activeDetent = next;
        _dragDeltaY = 0.0;
        _isDragging = false;
      });
      widget.onDetentChanged?.call(next);
      return;
    }

    if (canCollapse &&
        ((_dragDeltaY > 48.0 && _dragDeltaY < viewportHeight * 0.46) ||
            (velocityY > 300.0 && velocityY < 1100.0))) {
      final next = ordered.first;
      HapticFeedback.selectionClick();
      setState(() {
        _activeDetent = next;
        _dragDeltaY = 0.0;
        _isDragging = false;
      });
      widget.onDetentChanged?.call(next);
      return;
    }

    final dismissThreshold = math.max(82.0, baseHeight * 0.22);
    final shouldDismiss = !widget.interactiveDismissDisabled &&
        (_dragDeltaY > dismissThreshold ||
            velocityY > (canCollapse ? 1100.0 : 460.0));

    setState(() {
      _dragDeltaY = 0.0;
      _isDragging = false;
    });

    if (shouldDismiss) {
      HapticFeedback.lightImpact();
      widget.onDismiss?.call();
    }
  }

  void _handleDragCancel() {
    if (!_isDragging && _dragDeltaY == 0.0) return;
    setState(() {
      _dragDeltaY = 0.0;
      _isDragging = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = resolveMiniAppShellTheme(context, tier: widget.tier);
    final animDuration = theme.reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 240);

    if (!widget.bounded) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          widget.backgroundChild,
          if (widget.isPresented) ...[
            const SizedBox(height: 12),
            _buildSheetSurface(
              context: context,
              theme: theme,
              bounded: false,
              viewportHeight: 420.0,
            ),
          ],
        ],
      );
    }

    return LayoutBuilder(
      builder: (ctx, box) {
        final viewportH = box.maxHeight;
        final baseSheetH = widget.fullScreenCover
            ? viewportH
            : viewportH * _activeDetent.heightFraction;
        final double liveSheetH;
        final double translateDown;
        if (widget.fullScreenCover) {
          liveSheetH = viewportH;
          translateDown = 0.0;
        } else if (_dragDeltaY < 0) {
          liveSheetH = (baseSheetH - _dragDeltaY)
              .clamp(viewportH * 0.30, viewportH * 0.94);
          translateDown = 0.0;
        } else {
          liveSheetH = baseSheetH;
          translateDown = _dragDeltaY;
        }

        final dismissProgress =
            (translateDown / math.max(120.0, baseSheetH * 0.7)).clamp(0.0, 1.0);
        final bool applyDepthRecession =
            widget.isPresented && !widget.fullScreenCover;
        final double depthProgress =
            applyDepthRecession ? (1.0 - dismissProgress) : 0.0;
        final double stageScale = (theme.reduceMotion || !applyDepthRecession)
            ? 1.0
            : ui.lerpDouble(1.0, 0.95, depthProgress)!;
        final double stageRadius = (theme.reduceMotion || !applyDepthRecession)
            ? 0.0
            : ui.lerpDouble(0.0, 18.0, depthProgress)!;
        final double scrimAlpha = applyDepthRecession
            ? (theme.isDark ? 0.40 : 0.22) * depthProgress
            : 0.0;

        // Keep `widget.backgroundChild` mounted at a stable ancestor slot across
        // `isPresented` transitions so its State, input controllers, and scroll
        // offsets are never disposed/recreated when opening or dismissing the sheet.
        final Widget stagedBackground = theme.reduceMotion
            ? KeyedSubtree(
                key: const ValueKey('scripting-interactive-sheet-depth-stage'),
                child: widget.backgroundChild,
              )
            : DecoratedBox(
                decoration: BoxDecoration(
                  color: applyDepthRecession
                      ? (theme.isDark
                          ? Colors.black
                          : Colors.black.withValues(alpha: 0.90))
                      : Colors.transparent,
                ),
                child: AnimatedScale(
                  key: const ValueKey('scripting-interactive-sheet-depth-stage'),
                  scale: stageScale,
                  duration: _isDragging ? Duration.zero : animDuration,
                  curve: Curves.easeOutCubic,
                  child: ClipRSuperellipse(
                    borderRadius: BorderRadius.circular(stageRadius),
                    clipBehavior:
                        stageRadius > 0.0 ? Clip.antiAlias : Clip.none,
                    child: widget.backgroundChild,
                  ),
                ),
              );

        return Stack(
          fit: StackFit.expand,
          children: [
            if (!widget.overlayMode) Positioned.fill(child: stagedBackground),
            if (widget.isPresented && !widget.fullScreenCover)
              Positioned.fill(
                child: GestureDetector(
                  key: const ValueKey('scripting-interactive-sheet-backdrop'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    if (widget.interactiveDismissDisabled) return;
                    HapticFeedback.selectionClick();
                    widget.onDismiss?.call();
                  },
                  child: AnimatedContainer(
                    duration: _isDragging ? Duration.zero : animDuration,
                    color: Colors.black.withValues(alpha: scrimAlpha),
                  ),
                ),
              ),
            if (widget.isPresented)
              Align(
                alignment: Alignment.bottomCenter,
                child: Transform.translate(
                  offset: Offset(0, translateDown),
                  child: AnimatedContainer(
                    key: const ValueKey('scripting-interactive-sheet-surface'),
                    duration: _isDragging ? Duration.zero : animDuration,
                    curve: Curves.easeOutCubic,
                    width: double.infinity,
                    height: liveSheetH,
                    child: _buildSheetSurface(
                      context: ctx,
                      theme: theme,
                      bounded: true,
                      viewportHeight: viewportH,
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildSheetSurface({
    required BuildContext context,
    required MiniAppThemeData theme,
    required bool bounded,
    required double viewportHeight,
  }) {
    final trimmedTitle = widget.title?.trim() ?? '';
    final topRadius = widget.fullScreenCover
        ? BorderRadius.zero
        : const BorderRadius.vertical(top: Radius.circular(28.0));

    final grabberAndHeader = GestureDetector(
      key: const ValueKey('scripting-interactive-sheet-grabber'),
      behavior: HitTestBehavior.opaque,
      onVerticalDragStart: _handleDragStart,
      onVerticalDragUpdate: (d) => _handleDragUpdate(d, viewportHeight),
      onVerticalDragEnd: (d) => _handleDragEnd(d, viewportHeight),
      onVerticalDragCancel: _handleDragCancel,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!widget.fullScreenCover && widget.showDragIndicator)
            Center(
              child: Container(
                key: const ValueKey('scripting-interactive-sheet-drag-indicator'),
                margin: const EdgeInsets.only(top: 10.0, bottom: 6.0),
                width: 36.0,
                height: 4.0,
                decoration: BoxDecoration(
                  color: theme.colors.textMuted.withValues(
                    alpha: theme.isDark ? 0.42 : 0.32,
                  ),
                  borderRadius: BorderRadius.circular(99.0),
                ),
              ),
            )
          else if (!widget.fullScreenCover)
            const SizedBox(height: 10.0)
          else
            SizedBox(height: MediaQuery.paddingOf(context).top + 6.0),
          Padding(
            padding: const EdgeInsets.fromLTRB(20.0, 2.0, 14.0, 12.0),
            child: SizedBox(
              height: 34.0,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  if (trimmedTitle.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 44.0),
                      child: Text(
                        trimmedTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 17.0 * theme.typography.scale,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -0.25,
                          fontFamily: theme.typography.fontFamilyName,
                          color: theme.colors.text,
                        ),
                      ),
                    ),
                  Align(
                    alignment: Alignment.centerRight,
                    child: MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GrassBagSpringTap(
                        key: const ValueKey(
                          'scripting-interactive-sheet-close',
                        ),
                        haptic: true,
                        pressedScale: 0.90,
                        isCircle: true,
                        onTap: () => widget.onDismiss?.call(),
                        child: ScriptingIos27GlassSurface(
                          key: const ValueKey(
                            'scripting-interactive-sheet-close-surface',
                          ),
                          theme: theme,
                          tier: widget.tier,
                          isCircle: true,
                          width: 30.0,
                          height: 30.0,
                          alignment: Alignment.center,
                          useBackdropFilter: widget.fullScreenCover,
                          clearGlass: true,
                          elevatedShadow: false,
                          interactiveGlow: true,
                          child: Icon(
                            CupertinoIcons.xmark,
                            size: 13.5,
                            color: theme.highContrast
                                ? theme.colors.text
                                : theme.colors.textSecondary,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );

    final Widget content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: bounded ? MainAxisSize.max : MainAxisSize.min,
      children: [
        grabberAndHeader,
        if (bounded)
          Expanded(
            child: SingleChildScrollView(
              physics: const BouncingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
              padding: EdgeInsets.fromLTRB(
                20.0,
                4.0,
                20.0,
                math.max(22.0, MediaQuery.paddingOf(context).bottom + 14.0),
              ),
              child: widget.sheetChild,
            ),
          )
        else
          Padding(
            padding: const EdgeInsets.fromLTRB(18.0, 4.0, 18.0, 16.0),
            child: widget.sheetChild,
          ),
      ],
    );

    if (widget.fullScreenCover) {
      return DecoratedBox(
        decoration: BoxDecoration(color: theme.colors.background),
        child: content,
      );
    }

    return ScriptingIos27GlassSurface(
      theme: theme,
      tier: widget.tier,
      borderRadius: topRadius,
      clearGlass: false,
      useSheetSettings: true,
      elevatedShadow: true,
      child: content,
    );
  }
}
