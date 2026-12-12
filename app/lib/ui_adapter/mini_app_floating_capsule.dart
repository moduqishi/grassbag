import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../theme/grassbag_theme.dart';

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

  @override
  void initState() {
    super.initState();
    _scheduleObstacleScan(immediate: true);
    _resetIdleDimTimer();
  }

  @override
  void didUpdateWidget(covariant GbMiniAppFloatingOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.layoutSignal != widget.layoutSignal ||
        oldWidget.canNavigateBack != widget.canNavigateBack) {
      _scheduleObstacleScan();
    }
  }

  @override
  void dispose() {
    _scanDebounce?.cancel();
    _idleDimTimer?.cancel();
    super.dispose();
  }

  void _resetIdleDimTimer() {
    _idleDimTimer?.cancel();
    if (_isDimmed && mounted) {
      setState(() => _isDimmed = false);
    }
    _idleDimTimer = Timer(const Duration(milliseconds: 3600), () {
      if (mounted && !_isHovering && !widget.hasError) {
        setState(() => _isDimmed = true);
      }
    });
  }

  void recheckAvoidance() {
    _scheduleObstacleScan();
  }

  void resetPositionToAuto() {
    _scheduleObstacleScan(immediate: true);
    _resetIdleDimTimer();
  }

  void _scheduleObstacleScan({bool immediate = false}) {
    _scanDebounce?.cancel();
    if (immediate) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _runObstacleScan());
      WidgetsBinding.instance.ensureVisualUpdate();
      return;
    }
    _scanDebounce = Timer(const Duration(milliseconds: 45), () {
      if (!mounted) return;
      if (WidgetsBinding.instance.schedulerPhase.name == 'idle') {
        _runObstacleScan();
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) => _runObstacleScan());
        WidgetsBinding.instance.ensureVisualUpdate();
      }
    });
  }

  void _runObstacleScan() {
    if (!mounted) return;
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
    final t = GrassBagTokens.of(context);
    final mq = MediaQuery.of(context);
    final safePad = mq.padding;
    final capsuleSize = GbMiniAppCapsuleLayoutSolver.defaultCapsuleSize;

    return LayoutBuilder(
      builder: (ctx, constraints) {
        final viewport = Size(
          constraints.maxWidth.isFinite ? constraints.maxWidth : mq.size.width,
          constraints.maxHeight.isFinite ? constraints.maxHeight : mq.size.height,
        );
        if ((viewport.width - _lastViewport.width).abs() > 1 ||
            (viewport.height - _lastViewport.height).abs() > 1 ||
            (safePad.top - _lastSafePad.top).abs() > 1 ||
            (safePad.right - _lastSafePad.right).abs() > 1) {
          _lastViewport = viewport;
          _lastSafePad = safePad;
          _scheduleObstacleScan();
        }

        final capsuleRect = GbMiniAppCapsuleLayoutSolver.resolveTopRightRect(
          viewport: viewport,
          safePadding: safePad,
          capsuleSize: capsuleSize,
        );

        final targetOpacity = (_isHovering || widget.hasError)
            ? 1.0
            : (_isScrolling ? 0.55 : (_isDimmed ? 0.72 : 0.94));

        final effectiveMq = _mediaQueryTopExtra > 0.0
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

        return NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n is ScrollStartNotification && !_isScrolling) {
              setState(() => _isScrolling = true);
            } else if (n is ScrollEndNotification && _isScrolling) {
              setState(() => _isScrolling = false);
            }
            return false;
          },
          child: Stack(
            key: _stackKey,
            fit: StackFit.expand,
            children: [
              // Mini-App Content Canvas with Adaptive Top Avoidance when Top-Right is Occluded
              AnimatedPadding(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                padding: EdgeInsets.only(top: _physicalTopShift),
                child: adaptedContent,
              ),

              // Fixed Top-Right Liquid Glass Control Capsule
              Positioned(
                left: capsuleRect.left,
                top: capsuleRect.top,
                width: capsuleRect.width,
                height: capsuleRect.height,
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
                  child: AnimatedOpacity(
                    duration: const Duration(milliseconds: 220),
                    opacity: targetOpacity,
                    child: _buildCapsulePill(context, t),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildCapsulePill(BuildContext context, GrassBagTokens t) {
    final bgColor = t.isDark
        ? const Color(0xBF18202C)
        : const Color(0xCCFFFFFF);
    final borderColor = t.isDark
        ? Colors.white.withValues(alpha: 0.18)
        : Colors.black.withValues(alpha: 0.11);
    final iconColor = t.isDark ? Colors.white.withValues(alpha: 0.92) : const Color(0xFF1A2230);

    final pillContent = Container(
      key: const ValueKey('mini_app_top_right_capsule'),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: borderColor, width: 0.75),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: t.isDark ? 0.32 : 0.10),
            blurRadius: 14,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Row(
        children: [
          // Left: Quick Menu (`···`)
          Expanded(
            child: Semantics(
              button: true,
              label: '小程序菜单',
              child: Tooltip(
                message: '小程序菜单',
                child: InkWell(
                  borderRadius: const BorderRadius.horizontal(left: Radius.circular(999)),
                  onTap: () {
                    HapticFeedback.selectionClick();
                    _resetIdleDimTimer();
                    widget.onOpenMenu();
                  },
                  child: SizedBox.expand(
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        Icon(CupertinoIcons.ellipsis, size: 15.5, color: iconColor),
                        if (widget.hasError)
                          Positioned(
                            right: 7,
                            top: 6,
                            child: Container(
                              width: 6,
                              height: 6,
                              decoration: BoxDecoration(
                                color: t.err,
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
          // Crisp Center Hairline
          Container(
            width: 0.75,
            height: 14,
            color: borderColor,
          ),
          // Right: Back (in modal/subpage) or Close Mini-App (`×`)
          Expanded(
            child: Semantics(
              button: true,
              label: widget.canNavigateBack ? '返回上页' : '关闭小程序',
              child: Tooltip(
                message: widget.canNavigateBack ? '返回上页（长按直接退出）' : '关闭小程序',
                child: InkWell(
                  borderRadius: const BorderRadius.horizontal(right: Radius.circular(999)),
                  onTap: () {
                    HapticFeedback.selectionClick();
                    _resetIdleDimTimer();
                    widget.onBackOrClose();
                  },
                  onLongPress: widget.canNavigateBack && widget.onForceClose != null
                      ? () {
                          HapticFeedback.mediumImpact();
                          widget.onForceClose!();
                        }
                      : null,
                  child: SizedBox.expand(
                    child: Center(
                      child: Icon(
                        widget.canNavigateBack
                            ? CupertinoIcons.chevron_back
                            : CupertinoIcons.xmark,
                        size: widget.canNavigateBack ? 14.5 : 13.5,
                        color: iconColor,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );

    if (widget.tier == GrassBagGlassTier.solid) {
      return pillContent;
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(999),
      child: BackdropFilter(
        filter: ui.ImageFilter.blur(sigmaX: 16, sigmaY: 16),
        child: pillContent,
      ),
    );
  }
}
