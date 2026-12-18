import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../theme/grassbag_glass.dart';
import '../theme/grassbag_theme.dart';
import 'mini_app_theme.dart';

/// Marks an interactive or header UI element inside a Mini-App so the host overlay
/// detects when it would be occluded by the fixed top-right capsule and shifts the
/// Mini-App's top content downward adaptively.
@immutable
class GbMiniAppAvoidanceTarget {
  const GbMiniAppAvoidanceTarget({
    this.weight = 3.0,
    this.label,
  });

  final double weight;
  final String? label;
}

/// Lightweight metadata wrapper marking Mini-App navigation bars, toolbars, tab bars,
/// buttons, and inputs as high-priority avoidance regions for [GbMiniAppFloatingOverlay].
class GbMiniAppAvoidanceRegion extends StatelessWidget {
  const GbMiniAppAvoidanceRegion({
    super.key,
    required this.child,
    this.weight = 3.0,
    this.label,
  });

  final Widget child;
  final double weight;
  final String? label;

  @override
  Widget build(BuildContext context) {
    return MetaData(
      behavior: HitTestBehavior.translucent,
      metaData: GbMiniAppAvoidanceTarget(weight: weight, label: label),
      child: child,
    );
  }
}

/// Detected obstacle rectangle in host/content local coordinates.
@immutable
class GbMiniAppObstacle {
  const GbMiniAppObstacle({
    required this.rect,
    this.weight = 1.0,
  });

  final Rect rect;
  final double weight;
}

/// Pure, deterministic layout solver for the Mini-App top-right control capsule.
///
/// The capsule is ALWAYS anchored consistently in the top-right corner (`··· | ×` or
/// `··· | ‹`) so users never have to hunt for a wandering button. When any interactive
/// control, navigation title, toolbar item, or text field inside the Mini-App would
/// collide with the fixed top-right capsule, [solveTopContentInset] computes the exact
/// downward shift needed to clear the capsule cleanly.
class GbMiniAppCapsuleLayoutSolver {
  const GbMiniAppCapsuleLayoutSolver._();

  static const Size defaultCapsuleSize = Size(76, 32);
  static const Size dockedCapsuleSize = Size(66, 30);
  static const double capsuleTopMargin = 8.0;
  static const double capsuleRightMargin = 12.0;
  static const double comfortHalo = 4.0;
  static const double clearanceGap = 8.0;

  /// Resolves the canonical fixed top-right rectangle of the Mini-App capsule.
  static Rect resolveTopRightRect({
    required Size viewport,
    required EdgeInsets safePadding,
    Size capsuleSize = defaultCapsuleSize,
  }) {
    final cw = capsuleSize.width;
    final ch = capsuleSize.height;
    final rightX = (viewport.width - safePadding.right - cw - capsuleRightMargin)
        .clamp(8.0, math.max(8.0, viewport.width - cw - 8.0))
        .toDouble();
    final topY = (safePadding.top + capsuleTopMargin)
        .clamp(8.0, math.max(8.0, viewport.height - ch - 8.0))
        .toDouble();
    return Rect.fromLTWH(rightX, topY, cw, ch);
  }

  /// Computes weighted overlap area between [capsuleRect] (with comfort halo) and [obstacles].
  static double computeCollisionScore(
    Rect capsuleRect,
    List<GbMiniAppObstacle> obstacles, {
    double halo = comfortHalo,
  }) {
    if (obstacles.isEmpty) return 0.0;
    final expanded = capsuleRect.inflate(halo);
    var total = 0.0;
    for (final obs in obstacles) {
      if (!expanded.overlaps(obs.rect)) continue;
      final inter = expanded.intersect(obs.rect);
      if (inter.width > 0 && inter.height > 0) {
        total += inter.width * inter.height * obs.weight;
      }
    }
    return total;
  }

  /// Solves the exact downward top-content shift needed so no unshifted obstacle in
  /// [obstacles] is occluded by the fixed top-right capsule.
  ///
  /// - When the top-right corner is unobstructed, returns `topInset = 0.0, occluded = false`.
  /// - When one or more top widgets collide with the capsule (including [halo]), returns
  ///   the minimum downward shift required so the highest colliding widget's top edge clears
  ///   `capsuleRect.bottom + clearanceGap`.
  static ({Rect capsuleRect, double topInset, bool occluded}) solveTopContentInset({
    required Size viewport,
    required EdgeInsets safePadding,
    required List<GbMiniAppObstacle> obstacles,
    Size capsuleSize = defaultCapsuleSize,
    double halo = comfortHalo,
    double clearanceGap = GbMiniAppCapsuleLayoutSolver.clearanceGap,
  }) {
    final capsuleRect = resolveTopRightRect(
      viewport: viewport,
      safePadding: safePadding,
      capsuleSize: capsuleSize,
    );
    if (obstacles.isEmpty || viewport.isEmpty) {
      return (capsuleRect: capsuleRect, topInset: 0.0, occluded: false);
    }

    final probe = capsuleRect.inflate(halo);
    final clearBottom = capsuleRect.bottom + clearanceGap;
    final maxShift = math.min(
      math.max(0.0, viewport.height * 0.28),
      clearBottom,
    );

    var maxNeededShift = 0.0;
    var occluded = false;
    for (final obs in obstacles) {
      if (!probe.overlaps(obs.rect)) continue;
      final inter = probe.intersect(obs.rect);
      if (inter.width <= 0.5 || inter.height <= 0.5) continue;
      occluded = true;
      final needed = (clearBottom - obs.rect.top).clamp(0.0, maxShift).toDouble();
      if (needed > maxNeededShift) {
        maxNeededShift = needed;
      }
    }

    return (
      capsuleRect: capsuleRect,
      topInset: occluded ? maxNeededShift : 0.0,
      occluded: occluded,
    );
  }
}

/// Fast, bounded render-tree scanner that detects interactive controls, navigation titles,
/// toolbars, buttons, text inputs, and labels inside the running Mini-App canvas.
class GbMiniAppObstacleScanner {
  const GbMiniAppObstacleScanner._();

  static const int _maxVisitedNodes = 1500;

  /// Scans rendered UI elements inside [contentKey] and returns their bounds in
  /// [contentKey]-local coordinates (so coordinates stay invariant under any outer
  /// physical top padding shift applied by [GbMiniAppFloatingOverlay]).
  static List<GbMiniAppObstacle> scan({
    required BuildContext hostContext,
    required GlobalKey contentKey,
    required Size viewport,
  }) {
    final hostRo = hostContext.findRenderObject();
    final contentRo = contentKey.currentContext?.findRenderObject();
    if (hostRo is! RenderBox ||
        contentRo is! RenderBox ||
        !hostRo.attached ||
        !contentRo.attached ||
        !contentRo.hasSize ||
        contentRo.size.isEmpty) {
      return const [];
    }

    final boundsRect = Offset.zero & contentRo.size;
    final obstacles = <GbMiniAppObstacle>[];
    var visited = 0;

    Rect? boxRectInContent(RenderBox box) {
      if (!box.hasSize || box.size.isEmpty) return null;
      try {
        final topLeft = box.localToGlobal(Offset.zero, ancestor: contentRo);
        final rect = topLeft & box.size;
        if (!boundsRect.overlaps(rect)) return null;
        return rect.intersect(boundsRect);
      } catch (_) {
        return null;
      }
    }

    void visit(RenderObject node) {
      if (visited >= _maxVisitedNodes) return;
      if (node is RenderOffstage && node.offstage) return;
      if (node is RenderIndexedStack) {
        final targetIndex = node.index;
        if (targetIndex == null) return;
        var childIdx = 0;
        RenderBox? child = node.firstChild;
        while (child != null) {
          if (childIdx == targetIndex) {
            visit(child);
            break;
          }
          childIdx++;
          child = node.childAfter(child);
        }
        return;
      }
      visited++;

      if (node is RenderMetaData && node.metaData is GbMiniAppAvoidanceTarget) {
        final target = node.metaData as GbMiniAppAvoidanceTarget;
        final rect = boxRectInContent(node);
        if (rect != null && rect.width >= 10 && rect.height >= 10) {
          final coversWholePage =
              rect.width > viewport.width * 0.88 && rect.height > viewport.height * 0.45;
          if (!coversWholePage) {
            obstacles.add(GbMiniAppObstacle(rect: rect, weight: target.weight));
            return; // Already accounted for this control's bounding box.
          }
        }
      } else if (node is RenderEditable) {
        final rect = boxRectInContent(node);
        if (rect != null && rect.width >= 16 && rect.height >= 14) {
          obstacles.add(GbMiniAppObstacle(rect: rect, weight: 2.2));
          return;
        }
      } else if (node is RenderSemanticsAnnotations) {
        final props = node.properties;
        final isInteractiveOrHeader = props.button == true ||
            props.textField == true ||
            props.header == true ||
            props.toggled != null ||
            props.slider == true;
        if (isInteractiveOrHeader) {
          final rect = boxRectInContent(node);
          if (rect != null &&
              rect.width >= 16 &&
              rect.height >= 16 &&
              !(rect.width > viewport.width * 0.88 && rect.height > viewport.height * 0.35)) {
            obstacles.add(GbMiniAppObstacle(rect: rect, weight: 2.0));
          }
        }
      } else if (node is RenderPointerListener) {
        final rect = boxRectInContent(node);
        if (rect != null &&
            rect.width >= 18 &&
            rect.height >= 18 &&
            rect.width <= viewport.width * 0.72 &&
            rect.height <= 76) {
          obstacles.add(GbMiniAppObstacle(rect: rect, weight: 1.5));
        }
      } else if (node is RenderParagraph) {
        final rect = boxRectInContent(node);
        if (rect != null &&
            rect.width >= 12 &&
            rect.height >= 10 &&
            rect.height <= 56 &&
            rect.width <= viewport.width * 0.85) {
          obstacles.add(GbMiniAppObstacle(rect: rect, weight: 1.0));
        }
      }

      node.visitChildren(visit);
    }

    visit(contentRo);
    return obstacles;
  }
}

/// Apple iOS 27 translucent Liquid Glass control capsule for GrassBag Mini-Apps.
///
/// Replaces the legacy opaque WeChat-style pill and Material [InkWell] ripples with:
/// - Real [BackdropFilter] soft diffusion + [GrassBagFresnelGlassSurface] (`elevated: false`,
///   `paintTopSheen: false`) + [GrassBagSpringTap] (`pressedScale: 0.94`).
/// - Automatic adaptation to [MiniAppThemeScope], system `highContrast`, and `reduceTransparency`
///   (clean solid/outlined fallback for `minimalFlat`, `editorial`, `solidNative`, or high-contrast).
/// - Optional [dockedInNavBar] minimalist `30×30pt` twin-button layout for native navigation bars.
class MiniAppFloatingCapsule extends StatelessWidget {
  const MiniAppFloatingCapsule({
    super.key,
    required this.onOpenMenu,
    required this.onBackOrClose,
    this.onForceClose,
    this.onInteraction,
    this.canNavigateBack = false,
    this.hasError = false,
    this.dockedInNavBar = false,
    this.tier = GrassBagGlassTier.liquid,
    this.contentOpacity = 1.0,
  });

  final VoidCallback onOpenMenu;
  final VoidCallback onBackOrClose;
  final VoidCallback? onForceClose;
  final VoidCallback? onInteraction;
  final bool canNavigateBack;
  final bool hasError;
  final bool dockedInNavBar;
  final GrassBagGlassTier tier;
  final double contentOpacity;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final miniTheme = MiniAppThemeScope.maybeOf(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final isDark = miniTheme?.isDark ?? t.isDark;

    final bool themeRequestsNonGlass = miniTheme != null &&
        (miniTheme.reduceTransparency ||
            miniTheme.floatingGlassTier == GrassBagGlassTier.solid);
    final bool useSolidFallback =
        highContrast || tier == GrassBagGlassTier.solid || themeRequestsNonGlass;
    final bool isOutlined =
        !highContrast && miniTheme?.surfaceStyle == MiniAppSurfaceStyle.outlined;
    final GrassBagGlassTier effectiveTier = useSolidFallback
        ? GrassBagGlassTier.solid
        : (tier == GrassBagGlassTier.frosted ||
                miniTheme?.floatingGlassTier == GrassBagGlassTier.frosted
            ? GrassBagGlassTier.frosted
            : GrassBagGlassTier.liquid);

    final Color surfaceSolid = miniTheme?.colors.surfaceSolid ?? t.cardSolid;
    final Color iconColor = (miniTheme?.colors.text ?? t.text).withValues(
      alpha: highContrast ? 1.0 : (isDark ? 0.92 : 0.86),
    );
    final Color errorDotColor = miniTheme?.colors.error ?? t.err;
    final Color borderColor = highContrast
        ? (miniTheme?.colors.borderStrong ?? t.sepStrong)
        : (isOutlined
            ? (miniTheme?.colors.borderStrong ?? t.sepStrong)
            : (isDark
                ? Colors.white.withValues(alpha: useSolidFallback ? 0.12 : 0.18)
                : const Color(0xFF0E1E32).withValues(alpha: useSolidFallback ? 0.11 : 0.12)));
    final double borderWidth = highContrast ? 1.0 : (isOutlined ? 0.8 : 0.5);

    Widget wrapSurface({
      required Widget child,
      required double radius,
      required bool isCircle,
      required bool isPill,
      Key? containerKey,
    }) {
      if (useSolidFallback) {
        final ShapeBorder shape = isCircle
            ? CircleBorder(side: BorderSide(color: borderColor, width: borderWidth))
            : StadiumBorder(side: BorderSide(color: borderColor, width: borderWidth));
        return DecoratedBox(
          key: containerKey,
          decoration: ShapeDecoration(
            color: isOutlined ? surfaceSolid.withValues(alpha: 0.96) : surfaceSolid,
            shape: shape,
          ),
          child: child,
        );
      }

      return GrassBagGlass(
        key: containerKey,
        tier: effectiveTier,
        borderRadius: isPill ? 999.0 : radius,
        isOval: isCircle,
        elevated: false,
        clearGlass: false,
        interactiveGlow: true,
        clipBehavior: Clip.antiAlias,
        child: AnimatedOpacity(
          duration: (miniTheme?.reduceMotion ?? false)
              ? Duration.zero
              : const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          opacity: contentOpacity.clamp(0.35, 1.0),
          child: child,
        ),
      );
    }

    if (dockedInNavBar) {
      return SizedBox(
        key: const ValueKey('mini_app_top_right_capsule'),
        width: GbMiniAppCapsuleLayoutSolver.dockedCapsuleSize.width,
        height: GbMiniAppCapsuleLayoutSolver.dockedCapsuleSize.height,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _buildDockedIconButton(
              semanticsLabel: '小程序菜单',
              tooltip: '小程序菜单',
              icon: CupertinoIcons.ellipsis,
              iconSize: 14.5,
              iconColor: iconColor,
              errorDotColor: hasError ? errorDotColor : null,
              wrapSurface: (btn) => wrapSurface(
                child: btn,
                radius: 15.0,
                isCircle: true,
                isPill: false,
              ),
              onTap: () {
                onInteraction?.call();
                onOpenMenu();
              },
            ),
            const SizedBox(width: 6),
            _buildDockedIconButton(
              semanticsLabel: canNavigateBack ? '返回上页' : '关闭小程序',
              tooltip: canNavigateBack ? '返回上页（长按直接退出）' : '关闭小程序',
              icon: canNavigateBack ? CupertinoIcons.chevron_back : CupertinoIcons.xmark,
              iconSize: canNavigateBack ? 13.5 : 12.5,
              iconColor: iconColor,
              wrapSurface: (btn) => wrapSurface(
                child: btn,
                radius: 15.0,
                isCircle: true,
                isPill: false,
              ),
              onTap: () {
                onInteraction?.call();
                onBackOrClose();
              },
              onLongPress: canNavigateBack && onForceClose != null
                  ? () {
                      HapticFeedback.mediumImpact();
                      onInteraction?.call();
                      onForceClose!();
                    }
                  : null,
            ),
          ],
        ),
      );
    }

    final Widget pillInner = Row(
      children: [
        Expanded(
          child: Semantics(
            button: true,
            label: '小程序菜单',
            child: Tooltip(
              message: '小程序菜单',
              child: GrassBagSpringTap(
                pressedScale: 0.94,
                haptic: true,
                borderRadius: 16.0,
                onTap: () {
                  onInteraction?.call();
                  onOpenMenu();
                },
                child: SizedBox.expand(
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Icon(CupertinoIcons.ellipsis, size: 15.5, color: iconColor),
                      if (hasError)
                        Positioned(
                          right: 7,
                          top: 6,
                          child: Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              color: errorDotColor,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        Container(
          width: 0.5,
          height: 13,
          color: borderColor,
        ),
        Expanded(
          child: Semantics(
            button: true,
            label: canNavigateBack ? '返回上页' : '关闭小程序',
            child: Tooltip(
              message: canNavigateBack ? '返回上页（长按直接退出）' : '关闭小程序',
              child: GrassBagSpringTap(
                pressedScale: 0.94,
                haptic: true,
                borderRadius: 16.0,
                onTap: () {
                  onInteraction?.call();
                  onBackOrClose();
                },
                onLongPress: canNavigateBack && onForceClose != null
                    ? () {
                        HapticFeedback.mediumImpact();
                        onInteraction?.call();
                        onForceClose!();
                      }
                    : null,
                child: SizedBox.expand(
                  child: Center(
                    child: Icon(
                      canNavigateBack ? CupertinoIcons.chevron_back : CupertinoIcons.xmark,
                      size: canNavigateBack ? 14.5 : 13.0,
                      color: iconColor,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );

    return SizedBox(
      width: GbMiniAppCapsuleLayoutSolver.defaultCapsuleSize.width,
      height: GbMiniAppCapsuleLayoutSolver.defaultCapsuleSize.height,
      child: wrapSurface(
        containerKey: const ValueKey('mini_app_top_right_capsule'),
        child: pillInner,
        radius: 16.0,
        isCircle: false,
        isPill: true,
      ),
    );
  }

  Widget _buildDockedIconButton({
    required String semanticsLabel,
    required String tooltip,
    required IconData icon,
    required double iconSize,
    required Color iconColor,
    Color? errorDotColor,
    required Widget Function(Widget child) wrapSurface,
    required VoidCallback onTap,
    VoidCallback? onLongPress,
  }) {
    return Semantics(
      button: true,
      label: semanticsLabel,
      child: Tooltip(
        message: tooltip,
        child: GrassBagSpringTap(
          pressedScale: 0.94,
          haptic: true,
          isCircle: true,
          onTap: onTap,
          onLongPress: onLongPress,
          child: SizedBox(
            width: 30,
            height: 30,
            child: wrapSurface(
              Stack(
                alignment: Alignment.center,
                children: [
                  Icon(icon, size: iconSize, color: iconColor),
                  if (errorDotColor != null)
                    Positioned(
                      right: 5,
                      top: 5,
                      child: Container(
                        width: 5.5,
                        height: 5.5,
                        decoration: BoxDecoration(
                          color: errorDotColor,
                          shape: BoxShape.circle,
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
  }
}

/// Fixed top-right Liquid Glass control capsule (`··· | ×` or `··· | ‹`) with adaptive
/// top-content avoidance for full-screen Mini-App execution.
///
/// The capsule stays consistently anchored in the top-right corner so it never drifts or
/// jumps around the screen. Whenever any top-right UI inside the Mini-App would be
/// occluded by the capsule, the overlay adaptively pushes the Mini-App's top layout
/// downward:
/// 1. First via seamless `MediaQuery.padding.top` augmentation so full-bleed backdrops
///    (`ZStack ignoresSafeArea`, `NavigationStack`, `ScrollView`, `SafeArea`) keep a
///    continuous edge-to-edge background with zero top seam.
/// 2. Automatically falling back to smooth `AnimatedPadding(top: ...)` if the colliding
///    top component ignores `MediaQuery.padding.top` (e.g. raw `Column`/`Row` layouts).
///
/// When [dockedInNavBar] is `true`, renders the sleek `30×30pt` minimalist twin-button
/// cluster integrated into the native navigation bar and bypasses the 1,500-node render
/// tree avoidance scan to eliminate 2-frame layout jumps.
class GbMiniAppFloatingOverlay extends StatefulWidget {
  const GbMiniAppFloatingOverlay({
    super.key,
    required this.child,
    required this.onOpenMenu,
    required this.onBackOrClose,
    this.onForceClose,
    this.canNavigateBack = false,
    this.hasError = false,
    this.layoutSignal = 0,
    this.tier = GrassBagGlassTier.liquid,
    this.dockedInNavBar = false,
    this.idleDimming = true,
    this.idleDimDelay = const Duration(seconds: 3),
  });

  final Widget child;
  final VoidCallback onOpenMenu;
  final VoidCallback onBackOrClose;
  final VoidCallback? onForceClose;
  final bool canNavigateBack;
  final bool hasError;

  /// Increment whenever the Mini-App's page, tab, modal, or rendered tree changes
  /// so the overlay immediately re-evaluates top-right capsule occlusion.
  final int layoutSignal;
  final GrassBagGlassTier tier;

  /// When `true`, renders minimalist `30×30pt` twin glass buttons integrated into a
  /// native navigation bar and skips expensive obstacle scanning.
  final bool dockedInNavBar;

  /// When `true` in standalone floating mode, gently dims the capsule to ~`0.45`
  /// after [idleDimDelay] of inactivity and restores to `1.0` on interaction.
  final bool idleDimming;

  /// Idle timeout before gentle dimming engages (defaults to 3 seconds).
  final Duration idleDimDelay;

  /// Notifies the nearest ancestor [GbMiniAppFloatingOverlay] to re-check top-right
  /// occlusion (e.g. after internal `NavigationLink` push/pop transitions).
  static void requestAvoidanceRecheck(BuildContext context) {
    context.findAncestorStateOfType<GbMiniAppFloatingOverlayState>()?.recheckAvoidance();
  }

  @override
  State<GbMiniAppFloatingOverlay> createState() => GbMiniAppFloatingOverlayState();
}

class GbMiniAppFloatingOverlayState extends State<GbMiniAppFloatingOverlay> {
  final GlobalKey _contentKey = GlobalKey();
  final GlobalKey _stackKey = GlobalKey();

  double _mediaQueryTopExtra = 0.0;
  double _physicalTopShift = 0.0;
  bool _pendingMediaQueryVerify = false;
  bool _isHovering = false;
  bool _isDimmed = false;
  bool _isScrolling = false;
  bool _reduceMotion = false;
  Timer? _scanDebounce;
  Timer? _idleDimTimer;
  Size _lastViewport = Size.zero;
  EdgeInsets _lastSafePad = EdgeInsets.zero;

  /// Total downward top avoidance currently applied to keep Mini-App content clear
  /// of the fixed top-right capsule.
  double get activeTopAvoidanceInset => _mediaQueryTopExtra + _physicalTopShift;

  /// Seamless MediaQuery top inset portion currently active.
  double get mediaQueryTopExtra => _mediaQueryTopExtra;

  /// Physical padding top shift portion currently active.
  double get physicalTopShift => _physicalTopShift;

  /// Whether the standalone floating capsule is currently gently dimmed while idle.
  bool get isDimmed => _isDimmed;

  @override
  void initState() {
    super.initState();
    if (!widget.dockedInNavBar) {
      _scheduleObstacleScan(immediate: true);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextReduceMotion = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    final changed = nextReduceMotion != _reduceMotion;
    _reduceMotion = nextReduceMotion;
    if (changed || (_idleDimTimer == null && !_isDimmed && _shouldIdleDim)) {
      _resetIdleDimTimer();
    } else if (!_shouldIdleDim) {
      _idleDimTimer?.cancel();
      _idleDimTimer = null;
      _isDimmed = false;
    }
  }

  @override
  void didUpdateWidget(covariant GbMiniAppFloatingOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dockedInNavBar != widget.dockedInNavBar) {
      if (widget.dockedInNavBar) {
        _scanDebounce?.cancel();
        _idleDimTimer?.cancel();
        _pendingMediaQueryVerify = false;
        if (_mediaQueryTopExtra != 0.0 || _physicalTopShift != 0.0 || _isDimmed) {
          _mediaQueryTopExtra = 0.0;
          _physicalTopShift = 0.0;
          _isDimmed = false;
        }
      } else {
        _scheduleObstacleScan(immediate: true);
        _resetIdleDimTimer();
      }
      return;
    }

    if (oldWidget.idleDimming != widget.idleDimming ||
        oldWidget.idleDimDelay != widget.idleDimDelay ||
        oldWidget.hasError != widget.hasError) {
      _resetIdleDimTimer();
    }

    if (!widget.dockedInNavBar &&
        (oldWidget.layoutSignal != widget.layoutSignal ||
            oldWidget.canNavigateBack != widget.canNavigateBack)) {
      _scheduleObstacleScan();
    }
  }

  @override
  void dispose() {
    _scanDebounce?.cancel();
    _scanDebounce = null;
    _idleDimTimer?.cancel();
    _idleDimTimer = null;
    super.dispose();
  }

  bool get _shouldIdleDim {
    if (widget.dockedInNavBar || !widget.idleDimming || widget.hasError || _reduceMotion) {
      return false;
    }
    return true;
  }

  void _resetIdleDimTimer() {
    _idleDimTimer?.cancel();
    _idleDimTimer = null;
    if (_isDimmed && mounted) {
      setState(() => _isDimmed = false);
    }
    if (!_shouldIdleDim) return;
    _idleDimTimer = Timer(widget.idleDimDelay, () {
      if (mounted && !_isHovering && _shouldIdleDim) {
        setState(() => _isDimmed = true);
      }
    });
  }

  /// Immediately restores full capsule opacity and restarts the idle dimming timer.
  void wakeCapsule() {
    _resetIdleDimTimer();
  }

  void recheckAvoidance() {
    if (widget.dockedInNavBar) return;
    _scheduleObstacleScan();
  }

  void resetPositionToAuto() {
    if (!widget.dockedInNavBar) {
      _scheduleObstacleScan(immediate: true);
    }
    _resetIdleDimTimer();
  }

  void _scheduleObstacleScan({bool immediate = false}) {
    if (widget.dockedInNavBar) return;
    _scanDebounce?.cancel();
    if (immediate) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _runObstacleScan());
      WidgetsBinding.instance.ensureVisualUpdate();
      return;
    }
    _scanDebounce = Timer(const Duration(milliseconds: 45), () {
      if (!mounted || widget.dockedInNavBar) return;
      if (WidgetsBinding.instance.schedulerPhase.name == 'idle') {
        _runObstacleScan();
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) => _runObstacleScan());
        WidgetsBinding.instance.ensureVisualUpdate();
      }
    });
  }

  void _runObstacleScan() {
    if (!mounted || widget.dockedInNavBar) return;
    final stackCtx = _stackKey.currentContext;
    if (stackCtx == null) return;
    final box = stackCtx.findRenderObject();
    if (box is! RenderBox || !box.hasSize || box.size.isEmpty) return;

    final viewport = box.size;
    final safePadding = MediaQuery.paddingOf(context);
    final obstacles = GbMiniAppObstacleScanner.scan(
      hostContext: stackCtx,
      contentKey: _contentKey,
      viewport: viewport,
    );

    final direct = GbMiniAppCapsuleLayoutSolver.solveTopContentInset(
      viewport: viewport,
      safePadding: safePadding,
      obstacles: obstacles,
    );

    // Stage-1 verification frame: check whether increasing MediaQuery.padding.top cleared
    // the top-right collision. If not, fall back to physical AnimatedPadding!
    if (_pendingMediaQueryVerify) {
      _pendingMediaQueryVerify = false;
      if (!direct.occluded) {
        // MediaQuery push succeeded seamlessly with zero top seam!
        return;
      }
      // If MediaQuery didn't move the colliding widget at all, switch to physical top shift;
      // if it moved it partially, keep MediaQuery and cover only the remaining delta physically.
      final mqMovedPartially =
          _mediaQueryTopExtra > 0.5 && direct.topInset < _mediaQueryTopExtra - 2.0;
      final nextMq = mqMovedPartially ? _mediaQueryTopExtra : 0.0;
      final nextPhys = direct.topInset;
      if ((_mediaQueryTopExtra - nextMq).abs() > 0.5 ||
          (_physicalTopShift - nextPhys).abs() > 0.5) {
        setState(() {
          _mediaQueryTopExtra = nextMq;
          _physicalTopShift = nextPhys;
        });
      }
      return;
    }

    // Currently using MediaQuery top inset (Stage 1) with no physical shift:
    if (_mediaQueryTopExtra > 0.5 && _physicalTopShift <= 0.5) {
      if (direct.occluded) {
        // New colliding element appeared that didn't consume MediaQuery.padding.top.
        final mqMovedPartially = direct.topInset < _mediaQueryTopExtra - 2.0;
        setState(() {
          if (!mqMovedPartially) _mediaQueryTopExtra = 0.0;
          _physicalTopShift = direct.topInset;
        });
        return;
      }
      // Check unshifted positions (subtracting `_mediaQueryTopExtra`) to see if the new page
      // still needs top clearance or can relax cleanly back to 0!
      final unshifted = <GbMiniAppObstacle>[
        for (final obs in obstacles)
          GbMiniAppObstacle(
            rect: obs.rect.shift(Offset(0, -_mediaQueryTopExtra)),
            weight: obs.weight,
          ),
      ];
      final virtualResult = GbMiniAppCapsuleLayoutSolver.solveTopContentInset(
        viewport: viewport,
        safePadding: safePadding,
        obstacles: unshifted,
      );
      final targetMq = virtualResult.occluded ? virtualResult.topInset : 0.0;
      if ((_mediaQueryTopExtra - targetMq).abs() > 1.5) {
        setState(() {
          _mediaQueryTopExtra = targetMq;
          _pendingMediaQueryVerify = targetMq > 0.5;
        });
        if (targetMq > 0.5) {
          _scheduleObstacleScan(immediate: true);
        }
      }
      return;
    }

    // Currently using physical AnimatedPadding (Stage 2) — contentKey is INSIDE AnimatedPadding,
    // so `obstacles` are already strictly unshifted (zero oscillation!).
    if (_physicalTopShift > 0.5) {
      final unshifted = _mediaQueryTopExtra > 0.5
          ? <GbMiniAppObstacle>[
              for (final obs in obstacles)
                GbMiniAppObstacle(
                  rect: obs.rect.shift(Offset(0, -_mediaQueryTopExtra)),
                  weight: obs.weight,
                ),
            ]
          : obstacles;
      final solved = GbMiniAppCapsuleLayoutSolver.solveTopContentInset(
        viewport: viewport,
        safePadding: safePadding,
        obstacles: unshifted,
      );
      if (!solved.occluded) {
        setState(() {
          _mediaQueryTopExtra = 0.0;
          _physicalTopShift = 0.0;
        });
        return;
      }
      final desiredTotal = solved.topInset;
      final desiredPhys = (desiredTotal - _mediaQueryTopExtra).clamp(0.0, desiredTotal).toDouble();
      if ((_physicalTopShift - desiredPhys).abs() > 1.5) {
        setState(() {
          _physicalTopShift = desiredPhys;
        });
      }
      return;
    }

    // Currently unshifted (`_mediaQueryTopExtra == 0 && _physicalTopShift == 0`):
    if (direct.occluded && direct.topInset > 0.5) {
      // Try Stage 1 (seamless MediaQuery top inset) first and verify on the very next frame!
      setState(() {
        _mediaQueryTopExtra = direct.topInset;
        _physicalTopShift = 0.0;
        _pendingMediaQueryVerify = true;
      });
      _scheduleObstacleScan(immediate: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    final safePad = mq.padding;
    final reduceMotion = mq.disableAnimations;
    final capsuleSize = widget.dockedInNavBar
        ? GbMiniAppCapsuleLayoutSolver.dockedCapsuleSize
        : GbMiniAppCapsuleLayoutSolver.defaultCapsuleSize;

    return LayoutBuilder(
      builder: (ctx, constraints) {
        final viewport = Size(
          constraints.maxWidth.isFinite ? constraints.maxWidth : mq.size.width,
          constraints.maxHeight.isFinite ? constraints.maxHeight : mq.size.height,
        );
        if (!widget.dockedInNavBar &&
            ((viewport.width - _lastViewport.width).abs() > 1 ||
                (viewport.height - _lastViewport.height).abs() > 1 ||
                (safePad.top - _lastSafePad.top).abs() > 1 ||
                (safePad.right - _lastSafePad.right).abs() > 1)) {
          _lastViewport = viewport;
          _lastSafePad = safePad;
          _scheduleObstacleScan();
        }

        final capsuleRect = GbMiniAppCapsuleLayoutSolver.resolveTopRightRect(
          viewport: viewport,
          safePadding: safePad,
          capsuleSize: capsuleSize,
        );

        final bool allowIdleDim =
            !widget.dockedInNavBar && widget.idleDimming && !reduceMotion && !widget.hasError;
        final double targetOpacity = (widget.dockedInNavBar || _isHovering || widget.hasError)
            ? 1.0
            : (_isScrolling ? 0.52 : (allowIdleDim && _isDimmed ? 0.45 : 1.0));

        final effectiveMq = (!widget.dockedInNavBar && _mediaQueryTopExtra > 0.0)
            ? mq.copyWith(
                padding: mq.padding.copyWith(top: mq.padding.top + _mediaQueryTopExtra),
                viewPadding: mq.viewPadding.copyWith(
                  top: mq.viewPadding.top + _mediaQueryTopExtra,
                ),
              )
            : mq;
        final Widget adaptedContent = MediaQuery(
          data: effectiveMq,
          child: KeyedSubtree(
            key: _contentKey,
            child: widget.child,
          ),
        );

        final Widget contentLayer = widget.dockedInNavBar
            ? adaptedContent
            : AnimatedPadding(
                duration: reduceMotion ? Duration.zero : const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                padding: EdgeInsets.only(top: _physicalTopShift),
                child: adaptedContent,
              );

        void setScrollingState(bool scrolling, {bool resetIdle = false}) {
          if (SchedulerBinding.instance.schedulerPhase ==
              SchedulerPhase.persistentCallbacks) {
            SchedulerBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              if (_isScrolling != scrolling) {
                setState(() => _isScrolling = scrolling);
              }
              if (resetIdle) _resetIdleDimTimer();
            });
            return;
          }
          if (_isScrolling != scrolling) {
            setState(() => _isScrolling = scrolling);
          }
          if (resetIdle) _resetIdleDimTimer();
        }

        return NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (widget.dockedInNavBar) return false;
            if (n is ScrollStartNotification && !_isScrolling) {
              setScrollingState(true);
            } else if (n is ScrollEndNotification && _isScrolling) {
              setScrollingState(false, resetIdle: true);
            }
            return false;
          },
          child: Stack(
            key: _stackKey,
            fit: StackFit.expand,
            children: [
              // Mini-App Content Canvas with Adaptive Top Avoidance when Top-Right is Occluded
              contentLayer,

              // Fixed Top-Right Liquid Glass Control Capsule
              Positioned(
                left: capsuleRect.left,
                top: capsuleRect.top,
                width: capsuleRect.width,
                height: capsuleRect.height,
                child: Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: (_) => _resetIdleDimTimer(),
                  child: MouseRegion(
                    onEnter: (_) {
                      setState(() {
                        _isHovering = true;
                        _isDimmed = false;
                      });
                      _idleDimTimer?.cancel();
                    },
                    onExit: (_) {
                      setState(() => _isHovering = false);
                      _resetIdleDimTimer();
                    },
                    // Pass idle dimming to inner glyph opacity instead of wrapping
                    // the hardware BackdropFilter in an offscreen OpacityLayer subpass.
                    child: MiniAppFloatingCapsule(
                      onOpenMenu: widget.onOpenMenu,
                      onBackOrClose: widget.onBackOrClose,
                      onForceClose: widget.onForceClose,
                      onInteraction: _resetIdleDimTimer,
                      canNavigateBack: widget.canNavigateBack,
                      hasError: widget.hasError,
                      dockedInNavBar: widget.dockedInNavBar,
                      tier: widget.tier,
                      contentOpacity: targetOpacity,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
