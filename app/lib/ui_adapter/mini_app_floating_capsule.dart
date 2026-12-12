import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../theme/grassbag_theme.dart';

/// Marks an interactive or header UI element inside a Mini-App so the host floating
/// capsule automatically detects its screen-space bounds and dodges around it.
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

/// Detected obstacle rectangle in host-overlay local coordinates.
@immutable
class GbMiniAppObstacle {
  const GbMiniAppObstacle({
    required this.rect,
    this.weight = 1.0,
  });

  final Rect rect;
  final double weight;
}

/// Candidate dock slot along viewport edges for the floating control capsule.
@immutable
class GbMiniAppDockSlot {
  const GbMiniAppDockSlot({
    required this.id,
    required this.origin,
    required this.priority,
    required this.isRightEdge,
  });

  final String id;
  final Offset origin;
  final int priority;
  final bool isRightEdge;
}

/// Pure, deterministic layout solver that chooses the cleanest unobstructed position
/// for the Mini-App floating control capsule so it never covers buttons, toolbars,
/// navigation headers, search bars, or tab bars.
class GbMiniAppCapsuleLayoutSolver {
  const GbMiniAppCapsuleLayoutSolver._();

  static const Size defaultCapsuleSize = Size(76, 32);
  static const double comfortHalo = 6.0;

  /// Generates ergonomic edge dock slots inside [safePadding] (skipping macOS traffic lights).
  static List<GbMiniAppDockSlot> buildCandidateSlots({
    required Size viewport,
    required EdgeInsets safePadding,
    Size capsuleSize = defaultCapsuleSize,
    bool reserveMacTrafficLights = false,
  }) {
    final w = viewport.width;
    final h = viewport.height;
    final cw = capsuleSize.width;
    final ch = capsuleSize.height;

    final leftX = (safePadding.left + 10.0).clamp(8.0, math.max(8.0, w - cw - 8.0)).toDouble();
    final rightX = (w - safePadding.right - cw - 12.0).clamp(8.0, math.max(8.0, w - cw - 8.0)).toDouble();
    final minY = (safePadding.top + 8.0).clamp(8.0, math.max(8.0, h - ch - 8.0)).toDouble();
    final maxY = (h - safePadding.bottom - ch - 12.0).clamp(minY, math.max(minY, h - ch - 8.0)).toDouble();

    final upperY = (minY + 52.0).clamp(minY, maxY).toDouble();
    final upperMidY = ((minY + maxY) * 0.28).clamp(minY, maxY).toDouble();
    final midY = ((minY + maxY) * 0.48).clamp(minY, maxY).toDouble();
    final lowerMidY = ((minY + maxY) * 0.70).clamp(minY, maxY).toDouble();
    final aboveTabBarY = (maxY - 68.0).clamp(minY, maxY).toDouble();

    return <GbMiniAppDockSlot>[
      GbMiniAppDockSlot(id: 'top_right', origin: Offset(rightX, minY), priority: 0, isRightEdge: true),
      GbMiniAppDockSlot(id: 'bottom_right', origin: Offset(rightX, maxY), priority: 1, isRightEdge: true),
      GbMiniAppDockSlot(id: 'above_tab_right', origin: Offset(rightX, aboveTabBarY), priority: 2, isRightEdge: true),
      GbMiniAppDockSlot(id: 'upper_right', origin: Offset(rightX, upperY), priority: 3, isRightEdge: true),
      GbMiniAppDockSlot(id: 'lower_mid_right', origin: Offset(rightX, lowerMidY), priority: 4, isRightEdge: true),
      GbMiniAppDockSlot(id: 'mid_right', origin: Offset(rightX, midY), priority: 5, isRightEdge: true),
      GbMiniAppDockSlot(id: 'upper_mid_right', origin: Offset(rightX, upperMidY), priority: 6, isRightEdge: true),
      if (!reserveMacTrafficLights)
        GbMiniAppDockSlot(id: 'top_left', origin: Offset(leftX, minY), priority: 7, isRightEdge: false),
      GbMiniAppDockSlot(id: 'bottom_left', origin: Offset(leftX, maxY), priority: 8, isRightEdge: false),
      GbMiniAppDockSlot(id: 'above_tab_left', origin: Offset(leftX, aboveTabBarY), priority: 9, isRightEdge: false),
      GbMiniAppDockSlot(id: 'upper_left', origin: Offset(leftX, upperY), priority: 10, isRightEdge: false),
      GbMiniAppDockSlot(id: 'mid_left', origin: Offset(leftX, midY), priority: 11, isRightEdge: false),
    ];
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

  /// Clamps a user-dragged position cleanly inside the safe viewport and snaps to nearest side edge.
  static Offset snapToNearestEdge({
    required Offset rawOffset,
    required Size viewport,
    required EdgeInsets safePadding,
    Size capsuleSize = defaultCapsuleSize,
    bool reserveMacTrafficLights = false,
  }) {
    final cw = capsuleSize.width;
    final ch = capsuleSize.height;
    final leftX = (safePadding.left + 10.0).clamp(8.0, math.max(8.0, viewport.width - cw - 8.0)).toDouble();
    final rightX = (viewport.width - safePadding.right - cw - 12.0).clamp(8.0, math.max(8.0, viewport.width - cw - 8.0)).toDouble();
    final minY = (safePadding.top + 8.0).clamp(8.0, math.max(8.0, viewport.height - ch - 8.0)).toDouble();
    final maxY = (viewport.height - safePadding.bottom - ch - 12.0).clamp(minY, math.max(minY, viewport.height - ch - 8.0)).toDouble();

    final centerX = rawOffset.dx + cw * 0.5;
    final snapRight = centerX >= viewport.width * 0.5;
    final x = snapRight ? rightX : leftX;
    var y = rawOffset.dy.clamp(minY, maxY).toDouble();

    // Keep macOS window traffic lights unobstructed on top-left.
    if (reserveMacTrafficLights && !snapRight && y < minY + 42.0) {
      y = (minY + 42.0).clamp(minY, maxY).toDouble();
    }
    return Offset(x, y);
  }

  /// Solves the optimal position for the capsule given current live Mini-App [obstacles].
  ///
  /// - If [userAnchor] is provided and does not collide with any obstacle, honors it directly.
  /// - If [userAnchor] suddenly collides (e.g. Mini-App navigated to a screen with a button there),
  ///   automatically nudges to the closest unobstructed dock slot!
  /// - Otherwise picks the highest-priority clear slot (with hysteresis to avoid visual jitter).
  static ({Offset offset, String slotId, bool dodged}) solveBestPosition({
    required Size viewport,
    required EdgeInsets safePadding,
    required List<GbMiniAppObstacle> obstacles,
    Size capsuleSize = defaultCapsuleSize,
    bool reserveMacTrafficLights = false,
    Offset? userAnchor,
    String? currentSlotId,
  }) {
    final slots = buildCandidateSlots(
      viewport: viewport,
      safePadding: safePadding,
      capsuleSize: capsuleSize,
      reserveMacTrafficLights: reserveMacTrafficLights,
    );
    if (slots.isEmpty) {
      return (offset: Offset(12, safePadding.top + 8), slotId: 'fallback', dodged: false);
    }

    // 1. Respect manual drag anchor if it's currently unobstructed.
    if (userAnchor != null) {
      final snapped = snapToNearestEdge(
        rawOffset: userAnchor,
        viewport: viewport,
        safePadding: safePadding,
        capsuleSize: capsuleSize,
        reserveMacTrafficLights: reserveMacTrafficLights,
      );
      final userRect = snapped & capsuleSize;
      final userScore = computeCollisionScore(userRect, obstacles);
      if (userScore <= 0.1) {
        return (offset: snapped, slotId: 'user_custom', dodged: false);
      }
      // User anchor is now occluded by new UI! Pick closest zero-collision slot (or minimum score).
      GbMiniAppDockSlot best = slots.first;
      var bestScore = double.infinity;
      var bestDist = double.infinity;
      for (final slot in slots) {
        final sScore = computeCollisionScore(slot.origin & capsuleSize, obstacles);
        final dist = (slot.origin - snapped).distance;
        final isClear = sScore <= 0.1;
        final bestIsClear = bestScore <= 0.1;
        if (isClear && !bestIsClear) {
          best = slot;
          bestScore = sScore;
          bestDist = dist;
        } else if (isClear && bestIsClear) {
          if (dist < bestDist) {
            best = slot;
            bestScore = sScore;
            bestDist = dist;
          }
        } else if (!bestIsClear && sScore < bestScore) {
          best = slot;
          bestScore = sScore;
          bestDist = dist;
        }
      }
      return (offset: best.origin, slotId: best.id, dodged: true);
    }

    // 2. Automatic mode: evaluate every candidate slot.
    final scored = <({GbMiniAppDockSlot slot, double score})>[
      for (final slot in slots)
        (
          slot: slot,
          score: computeCollisionScore(slot.origin & capsuleSize, obstacles),
        ),
    ];

    // If top_right (primary ergonomic home) is completely clear, return it directly.
    if (scored.first.score <= 0.1) {
      return (offset: scored.first.slot.origin, slotId: scored.first.slot.id, dodged: false);
    }

    // Hysteresis: if we are already parked in a clean slot, stay put instead of hopping around.
    if (currentSlotId != null) {
      for (final item in scored) {
        if (item.slot.id == currentSlotId && item.score <= 0.1) {
          return (
            offset: item.slot.origin,
            slotId: item.slot.id,
            dodged: item.slot.id != 'top_right',
          );
        }
      }
    }

    // Pick the highest-priority clear slot.
    for (final item in scored) {
      if (item.score <= 0.1) {
        return (
          offset: item.slot.origin,
          slotId: item.slot.id,
          dodged: item.slot.id != 'top_right',
        );
      }
    }

    // All slots touch something (e.g. full-screen dense content): pick lowest weighted collision.
    scored.sort((a, b) {
      final cmp = a.score.compareTo(b.score);
      return cmp != 0 ? cmp : a.slot.priority.compareTo(b.slot.priority);
    });
    final winner = scored.first.slot;
    return (
      offset: winner.origin,
      slotId: winner.id,
      dodged: winner.id != 'top_right',
    );
  }
}

/// Fast, bounded render-tree scanner that detects interactive controls, navigation titles,
/// toolbars, tab bars, and text inputs inside the running Mini-App canvas.
class GbMiniAppObstacleScanner {
  const GbMiniAppObstacleScanner._();

  static const int _maxVisitedNodes = 1500;

  static List<GbMiniAppObstacle> scan({
    required BuildContext hostContext,
    required GlobalKey contentKey,
    required Size viewport,
  }) {
    final hostRo = hostContext.findRenderObject();
    final contentRo = contentKey.currentContext?.findRenderObject();
    if (hostRo is! RenderBox || contentRo is! RenderBox || !hostRo.attached || !contentRo.attached) {
      return const [];
    }

    final viewportRect = Offset.zero & viewport;
    final obstacles = <GbMiniAppObstacle>[];
    var visited = 0;

    Rect? boxRectInHost(RenderBox box) {
      if (!box.hasSize || box.size.isEmpty) return null;
      try {
        final topLeft = box.localToGlobal(Offset.zero, ancestor: hostRo);
        final rect = topLeft & box.size;
        if (!viewportRect.overlaps(rect)) return null;
        return rect.intersect(viewportRect);
      } catch (_) {
        return null;
      }
    }

    void visit(RenderObject node) {
      if (visited >= _maxVisitedNodes) return;
      visited++;

      if (node is RenderMetaData && node.metaData is GbMiniAppAvoidanceTarget) {
        final target = node.metaData as GbMiniAppAvoidanceTarget;
        final rect = boxRectInHost(node);
        if (rect != null && rect.width >= 10 && rect.height >= 10) {
          // Ignore giant full-page containers even if accidentally wrapped.
          final coversWholePage =
              rect.width > viewport.width * 0.88 && rect.height > viewport.height * 0.55;
          if (!coversWholePage) {
            obstacles.add(GbMiniAppObstacle(rect: rect, weight: target.weight));
            return; // Already accounted for this control's bounding box.
          }
        }
      } else if (node is RenderEditable) {
        final rect = boxRectInHost(node);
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
          final rect = boxRectInHost(node);
          if (rect != null &&
              rect.width >= 16 &&
              rect.height >= 16 &&
              !(rect.width > viewport.width * 0.88 && rect.height > viewport.height * 0.4)) {
            obstacles.add(GbMiniAppObstacle(rect: rect, weight: 2.0));
          }
        }
      } else if (node is RenderPointerListener) {
        final rect = boxRectInHost(node);
        if (rect != null &&
            rect.width >= 18 &&
            rect.height >= 18 &&
            rect.width <= viewport.width * 0.72 &&
            rect.height <= 76) {
          obstacles.add(GbMiniAppObstacle(rect: rect, weight: 1.5));
        }
      } else if (node is RenderParagraph) {
        final rect = boxRectInHost(node);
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

/// Ultra-minimal, draggable, edge-snapping, auto-dodging Liquid Glass floating overlay
/// for full-screen Mini-App execution.
///
/// Replaces heavy top headers and cluttered multi-button bars with a single 76×32 pill
/// (`··· | ×` or `··· | ‹`) that automatically scans the Mini-App's live UI layout and
/// smoothly dodges around navigation bars, toolbar buttons, search bars, and tab bars.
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
  /// so the capsule immediately re-checks for UI overlap.
  final int layoutSignal;
  final GrassBagGlassTier tier;

  @override
  State<GbMiniAppFloatingOverlay> createState() => GbMiniAppFloatingOverlayState();
}

class GbMiniAppFloatingOverlayState extends State<GbMiniAppFloatingOverlay> {
  final GlobalKey _contentKey = GlobalKey();
  final GlobalKey _stackKey = GlobalKey();

  Offset? _position;
  Offset? _userAnchor;
  String? _currentSlotId;
  bool _isDragging = false;
  bool _isHovering = false;
  bool _isDimmed = false;
  bool _isScrolling = false;
  Timer? _scanDebounce;
  Timer? _idleDimTimer;
  Size _lastViewport = Size.zero;

  bool get _reserveMacTrafficLights =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.macOS;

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
      if (mounted && !_isDragging && !_isHovering && !widget.hasError) {
        setState(() => _isDimmed = true);
      }
    });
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
      // Run immediately when idle so static screens dodge without waiting for user input!
      if (WidgetsBinding.instance.schedulerPhase.name == 'idle') {
        _runObstacleScan();
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) => _runObstacleScan());
        WidgetsBinding.instance.ensureVisualUpdate();
      }
    });
  }

  void _runObstacleScan() {
    if (!mounted || _isDragging) return;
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

    final solved = GbMiniAppCapsuleLayoutSolver.solveBestPosition(
      viewport: viewport,
      safePadding: safePadding,
      obstacles: obstacles,
      capsuleSize: GbMiniAppCapsuleLayoutSolver.defaultCapsuleSize,
      reserveMacTrafficLights: _reserveMacTrafficLights,
      userAnchor: _userAnchor,
      currentSlotId: _currentSlotId,
    );

    if (_position == null ||
        (_position! - solved.offset).distance > 1.5 ||
        _currentSlotId != solved.slotId) {
      setState(() {
        _position = solved.offset;
        _currentSlotId = solved.slotId;
      });
    }
  }

  void resetPositionToAuto() {
    _userAnchor = null;
    _currentSlotId = null;
    _scheduleObstacleScan(immediate: true);
    _resetIdleDimTimer();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final safePad = MediaQuery.paddingOf(context);
    final capsuleSize = GbMiniAppCapsuleLayoutSolver.defaultCapsuleSize;

    return LayoutBuilder(
      builder: (ctx, constraints) {
        final viewport = Size(
          constraints.maxWidth.isFinite ? constraints.maxWidth : MediaQuery.sizeOf(ctx).width,
          constraints.maxHeight.isFinite ? constraints.maxHeight : MediaQuery.sizeOf(ctx).height,
        );
        if ((viewport.width - _lastViewport.width).abs() > 1 ||
            (viewport.height - _lastViewport.height).abs() > 1) {
          _lastViewport = viewport;
          _scheduleObstacleScan();
        }

        final fallbackPos = Offset(
          (viewport.width - safePad.right - capsuleSize.width - 12.0)
              .clamp(8.0, math.max(8.0, viewport.width - capsuleSize.width - 8.0)),
          (safePad.top + 8.0).clamp(8.0, math.max(8.0, viewport.height - capsuleSize.height - 8.0)),
        );
        final pos = _position ?? fallbackPos;
        final clampedPos = Offset(
          pos.dx.clamp(6.0, math.max(6.0, viewport.width - capsuleSize.width - 6.0)),
          pos.dy.clamp(6.0, math.max(6.0, viewport.height - capsuleSize.height - 6.0)),
        );

        final targetOpacity = (_isDragging || _isHovering || widget.hasError)
            ? 1.0
            : (_isScrolling ? 0.42 : (_isDimmed ? 0.62 : 0.94));

        return NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n is ScrollStartNotification && !_isScrolling) {
              setState(() => _isScrolling = true);
            } else if (n is ScrollEndNotification) {
              if (_isScrolling) {
                setState(() => _isScrolling = false);
              }
              _scheduleObstacleScan();
            }
            return false;
          },
          child: Stack(
            key: _stackKey,
            fit: StackFit.expand,
            children: [
              // 100% Unobstructed Mini-App Content Canvas
              KeyedSubtree(
                key: _contentKey,
                child: widget.child,
              ),

              // Ultra-minimal Auto-Dodging Liquid Glass Capsule
              AnimatedPositioned(
                duration: _isDragging ? Duration.zero : const Duration(milliseconds: 280),
                curve: Curves.easeOutCubic,
                left: clampedPos.dx,
                top: clampedPos.dy,
                width: capsuleSize.width,
                height: capsuleSize.height,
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
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onPanStart: (_) {
                      HapticFeedback.selectionClick();
                      _idleDimTimer?.cancel();
                      setState(() {
                        _isDragging = true;
                        _isDimmed = false;
                      });
                    },
                    onPanUpdate: (details) {
                      setState(() {
                        final cur = _position ?? clampedPos;
                        _position = Offset(
                          (cur.dx + details.delta.dx)
                              .clamp(6.0, math.max(6.0, viewport.width - capsuleSize.width - 6.0)),
                          (cur.dy + details.delta.dy)
                              .clamp(6.0, math.max(6.0, viewport.height - capsuleSize.height - 6.0)),
                        );
                      });
                    },
                    onPanEnd: (_) {
                      final cur = _position ?? clampedPos;
                      final snapped = GbMiniAppCapsuleLayoutSolver.snapToNearestEdge(
                        rawOffset: cur,
                        viewport: viewport,
                        safePadding: safePad,
                        capsuleSize: capsuleSize,
                        reserveMacTrafficLights: _reserveMacTrafficLights,
                      );
                      setState(() {
                        _isDragging = false;
                        _userAnchor = snapped;
                        _position = snapped;
                        _currentSlotId = 'user_custom';
                      });
                      _scheduleObstacleScan(immediate: true);
                      _resetIdleDimTimer();
                    },
                    child: AnimatedOpacity(
                      duration: const Duration(milliseconds: 220),
                      opacity: targetOpacity,
                      child: _buildCapsulePill(context, t),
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

  Widget _buildCapsulePill(BuildContext context, GrassBagTokens t) {
    final bgColor = t.isDark
        ? const Color(0xBF18202C)
        : const Color(0xCCFFFFFF);
    final borderColor = t.isDark
        ? Colors.white.withValues(alpha: 0.18)
        : Colors.black.withValues(alpha: 0.11);
    final iconColor = t.isDark ? Colors.white.withValues(alpha: 0.92) : const Color(0xFF1A2230);

    final pillContent = Container(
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
                message: '更多操作（拖动可移动位置）',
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
