import 'dart:math' as math;
import 'dart:ui' as ui show ImageFilter, TileMode, lerpDouble;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart' show GlassAccessibilityData;

import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';

/// Unified Apple iPadOS 27 / iOS 27 adaptive page transition engine.
///
/// - **Pad / Tablet / Wide Screen** (`shortestSide >= 600` or `width >= 840`):
///   Replaces abrupt Material zoom/fade or flat 100%-width sweeps with a smooth
///   nonlinear Apple deceleration curve (`Cubic(0.28, 0.11, 0.22, 1.0)`, 360ms in /
///   300ms out): the underlying page recedes gently in spatial depth (`scale 1.0 → 0.965`,
///   subtle parallax & soft depth dim scrim) while the incoming page glides in over a
///   refined optical micro-distance (`8.5%` width) with crisp fade, subtle elevation shadow,
///   and interactive left-edge swipe-back gesture support.
/// - **Phone / Compact Viewport**:
///   Preserves snappy 120fps Cupertino interactive swipe-back transitions (`260ms / 220ms`).
/// - **Reduce Motion**:
///   Degrades cleanly to an accessible cross-fade without spatial sliding or scaling.
class GrassBagPageTransitionsBuilder extends PageTransitionsBuilder {
  const GrassBagPageTransitionsBuilder();

  static const Duration kPadForwardDuration = Duration(milliseconds: 360);
  static const Duration kPadReverseDuration = Duration(milliseconds: 300);
  static const Duration kPhoneForwardDuration = Duration(milliseconds: 260);
  static const Duration kPhoneReverseDuration = Duration(milliseconds: 220);

  static const Curve kPadForwardCurve = Cubic(0.28, 0.11, 0.22, 1.0);
  static const Curve kPadReverseCurve = Cubic(0.32, 0.0, 0.20, 1.0);

  /// Target scale for the receding underlying page when a new route pushes on Pad.
  static const double kPadSecondaryScale = 0.97;

  /// Subtle leftward parallax fraction applied to the receding underlying page.
  static const double kPadSecondaryParallaxDx = -0.024;

  /// Optical micro-distance slide-in fraction for incoming pages on Pad.
  static const double kPadIncomingSlideDx = 0.22;

  /// Fast optical fade completion fraction eliminating muddy text ghosting mid-flight.
  static const double kPadIncomingFadeCutoff = 0.28;

  /// Weightless entrance starting scale for incoming pages on Pad.
  static const double kPadIncomingStartScale = 0.988;

  /// Starting scale for centered floating Liquid Glass form sheets on Pad.
  static const double kPadSheetStartScale = 0.94;

  /// Continuous superellipse corner radius for centered floating Pad sheets.
  static const double kPadSheetCornerRadius = 28.0;

  /// Apple iPadOS HIG Sidebar outer reference radius (kept for concentric radius math).
  static const double kPadSidebarOuterRadius = 26.0;

  /// Uniform inset padding inside Pad sidebars (`12pt`).
  static const double kPadSidebarInnerPadding = 12.0;

  /// Apple iPadOS HIG native sidebar inner capsule corner radius (`13pt`, within 12–14pt).
  static const double kPadSidebarInnerRadius = 13.0;

  /// Apple iPadOS HIG rounded-square icon corner radius (`8pt`).
  static const double kPadSidebarIconRadius = 8.0;

  /// Delicate `0.5px` hairline vertical divider separating flush full-height sidebars
  /// from the main canvas (`white @ 0.08` dark / `black @ 0.07` light).
  static Color flushSidebarDividerColor(bool isDark, {bool highContrast = false}) {
    if (highContrast) {
      return isDark
          ? Colors.white.withValues(alpha: 0.28)
          : Colors.black.withValues(alpha: 0.24);
    }
    return isDark
        ? Colors.white.withValues(alpha: 0.08)
        : Colors.black.withValues(alpha: 0.07);
  }

  /// Apple iPadOS HIG Concentric Corner Radii formula:
  /// `R_inner = max(minRadius, R_outer - insetPadding)` so nested continuous
  /// superellipses stay mathematically parallel with even corner spacing.
  static double concentricRadius(
    double outerRadius,
    double insetPadding, {
    double minRadius = 8.0,
  }) =>
      math.max(minRadius, outerRadius - insetPadding);

  /// Returns whether [context] represents a Pad / Tablet / wide desktop viewport
  /// that should use Apple iPadOS 27 spatial depth transitions.
  static bool isPadViewport(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    return isPadSize(size);
  }

  /// Pure geometry predicate matching iPads, Android tablets, and wide desktop windows.
  static bool isPadSize(Size size) => size.shortestSide >= 600.0 || size.width >= 840.0;

  /// Returns a [PageTransitionsTheme] wiring [GrassBagPageTransitionsBuilder] across
  /// every platform so all `MaterialPageRoute`s automatically inherit Apple iPadOS 27 motion.
  static PageTransitionsTheme theme() => const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: GrassBagPageTransitionsBuilder(),
          TargetPlatform.iOS: GrassBagPageTransitionsBuilder(),
          TargetPlatform.macOS: GrassBagPageTransitionsBuilder(),
          TargetPlatform.linux: GrassBagPageTransitionsBuilder(),
          TargetPlatform.windows: GrassBagPageTransitionsBuilder(),
          TargetPlatform.fuchsia: GrassBagPageTransitionsBuilder(),
        },
      );

  /// Evaluates the outgoing underlying page depth scale at raw secondary progress [t] (`0..1`).
  static double evaluateSecondaryScale(double t, {bool reverse = false}) {
    final clamped = t.clamp(0.0, 1.0);
    final curved = (reverse ? kPadReverseCurve : kPadForwardCurve).transform(clamped);
    return ui.lerpDouble(1.0, kPadSecondaryScale, curved) ?? 1.0;
  }

  /// Evaluates the incoming page optical opacity at raw primary progress [t] (`0..1`).
  static double evaluateIncomingOpacity(double t, {bool reverse = false}) {
    final clamped = t.clamp(0.0, 1.0);
    final curved = (reverse ? kPadReverseCurve : kPadForwardCurve).transform(clamped);
    return (curved / kPadIncomingFadeCutoff).clamp(0.0, 1.0);
  }

  /// Shared transition builder used by both [GrassBagPageTransitionsBuilder]
  /// (for `MaterialPageRoute`) and [GrassBagAdaptivePageRoute].
  static Widget buildAdaptiveTransition<T>({
    required PageRoute<T> route,
    required BuildContext context,
    required Animation<double> animation,
    required Animation<double> secondaryAnimation,
    required Widget child,
  }) {
    final bounded = RepaintBoundary(child: child);
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    final isPad = isPadViewport(context);

    if (!isPad) {
      if (reduceMotion) {
        if (route.navigator?.userGestureInProgress == true) {
          return const CupertinoPageTransitionsBuilder().buildTransitions(
            route,
            context,
            animation,
            secondaryAnimation,
            bounded,
          );
        }
        return FadeTransition(opacity: animation, child: bounded);
      }
      return const CupertinoPageTransitionsBuilder().buildTransitions(
        route,
        context,
        animation,
        secondaryAnimation,
        bounded,
      );
    }

    if (reduceMotion) {
      if (route.navigator?.userGestureInProgress == true) {
        return _PadInteractiveSwipeTransition(
          animation: animation,
          secondaryAnimation: secondaryAnimation,
          child: bounded,
        );
      }
      return FadeTransition(opacity: animation, child: bounded);
    }

    return _PadSpatialDepthTransition(
      route: route,
      animation: animation,
      secondaryAnimation: secondaryAnimation,
      child: bounded,
    );
  }

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return buildAdaptiveTransition(
      route: route,
      context: context,
      animation: animation,
      secondaryAnimation: secondaryAnimation,
      child: child,
    );
  }
}

/// Compositor-friendly Apple iPadOS 27 spatial depth page transition:
/// - Outgoing page (`secondaryAnimation`): scales `1.0 → 0.965`, glides `-2.4%` left,
///   and picks up a soft depth dim overlay (`DecorationPosition.foreground`, zero remount).
/// - Incoming page (`animation`): glides in smoothly over a refined `8.5%` optical offset
///   with crisp fade (`0→1` over first 62%), subtle `0.988→1.0` scale, and soft left elevation
///   shadow — switching seamlessly to 1:1 finger tracking during interactive swipe-back!
class _PadSpatialDepthTransition<T> extends StatefulWidget {
  const _PadSpatialDepthTransition({
    required this.route,
    required this.animation,
    required this.secondaryAnimation,
    required this.child,
  });

  final PageRoute<T> route;
  final Animation<double> animation;
  final Animation<double> secondaryAnimation;
  final Widget child;

  @override
  State<_PadSpatialDepthTransition<T>> createState() =>
      _PadSpatialDepthTransitionState<T>();
}

class _PadSpatialDepthTransitionState<T> extends State<_PadSpatialDepthTransition<T>> {
  static final Animatable<double> _incomingFadeTween = CurveTween(
    curve: const Interval(0.0, GrassBagPageTransitionsBuilder.kPadIncomingFadeCutoff),
  );

  late Listenable _mergedListenable;
  late CurvedAnimation _primaryCurvedAnimation;
  late Animation<double> _fadeAnimation;

  @override
  void initState() {
    super.initState();
    _mergedListenable = Listenable.merge([widget.animation, widget.secondaryAnimation]);
    _initFadeAnimation();
  }

  void _initFadeAnimation() {
    _primaryCurvedAnimation = CurvedAnimation(
      parent: widget.animation,
      curve: GrassBagPageTransitionsBuilder.kPadForwardCurve,
      reverseCurve: GrassBagPageTransitionsBuilder.kPadReverseCurve,
    );
    _fadeAnimation = _primaryCurvedAnimation.drive(_incomingFadeTween);
  }

  @override
  void didUpdateWidget(covariant _PadSpatialDepthTransition<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final primaryChanged = oldWidget.animation != widget.animation;
    final secondaryChanged = oldWidget.secondaryAnimation != widget.secondaryAnimation;
    if (primaryChanged || secondaryChanged) {
      _mergedListenable = Listenable.merge([widget.animation, widget.secondaryAnimation]);
    }
    if (primaryChanged) {
      _primaryCurvedAnimation.dispose();
      _initFadeAnimation();
    }
  }

  @override
  void dispose() {
    _primaryCurvedAnimation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final textDirection = Directionality.of(context);
    final rtlSign = textDirection == TextDirection.rtl ? -1.0 : 1.0;

    return AnimatedBuilder(
      animation: _mergedListenable,
      child: widget.child,
      builder: (context, cachedChild) {
        final route = widget.route;
        final animation = widget.animation;
        final secondaryAnimation = widget.secondaryAnimation;
        final userGesture = route.navigator?.userGestureInProgress == true;
        final rawPrimary = animation.value.clamp(0.0, 1.0);
        final rawSecondary = secondaryAnimation.value.clamp(0.0, 1.0);

        final primaryReversing = animation.status == AnimationStatus.reverse;
        final secondaryReversing = secondaryAnimation.status == AnimationStatus.reverse;

        final primaryCurve = primaryReversing
            ? GrassBagPageTransitionsBuilder.kPadReverseCurve
            : GrassBagPageTransitionsBuilder.kPadForwardCurve;
        final secondaryCurve = secondaryReversing
            ? GrassBagPageTransitionsBuilder.kPadReverseCurve
            : GrassBagPageTransitionsBuilder.kPadForwardCurve;

        final pIn = userGesture ? rawPrimary : primaryCurve.transform(rawPrimary);
        final pOut = userGesture ? rawSecondary : secondaryCurve.transform(rawSecondary);

        // Outgoing recession (this page is underneath a newly pushed route)
        final outScale = ui.lerpDouble(
          1.0,
          GrassBagPageTransitionsBuilder.kPadSecondaryScale,
          pOut,
        )!;
        final outDxFraction =
            GrassBagPageTransitionsBuilder.kPadSecondaryParallaxDx * pOut * rtlSign;
        final outScrimAlpha = (isDark ? 0.14 : 0.06) * pOut;

        // Incoming entrance (this page is being pushed or interactively swiped back)
        final inDxFraction = userGesture
            ? (1.0 - pIn) * rtlSign
            : GrassBagPageTransitionsBuilder.kPadIncomingSlideDx * (1.0 - pIn) * rtlSign;
        final inScale = userGesture
            ? 1.0
            : ui.lerpDouble(
                GrassBagPageTransitionsBuilder.kPadIncomingStartScale,
                1.0,
                pIn,
              )!;

        // Clean zero-mud mid-flight optical edge rim & gentle corner rounding (zero dark shadow strip!).
        final inFlight = !route.isFirst && pIn < 0.996 && pIn > 0.004;
        final edgeStrength = (1.0 - pIn).clamp(0.0, 1.0) * (pIn > 0.01 ? 1.0 : 0.0);
        final flightRadius = inFlight ? 16.0 * (1.0 - pIn) : 0.0;
        final outRadius = pOut > 0.005 ? 14.0 * pOut : 0.0;

        // Keep widget tree structure 100% stable across 0..1 so stateful pushed pages
        // NEVER unmount/remount when crossing animation endpoints!
        final effectiveRadius = flightRadius > 0.5
            ? flightRadius
            : (outRadius > 0.5 ? outRadius : 0.0);

        final BorderSide flightBorder = (edgeStrength > 0.004 && !route.isFirst)
            ? BorderSide(
                color: (isDark ? Colors.white : Colors.black)
                    .withValues(alpha: (isDark ? 0.07 : 0.05) * edgeStrength),
                width: 0.5,
              )
            : BorderSide.none;

        final combinedScale = outScale * inScale;
        final combinedDx = outDxFraction + inDxFraction;

        return FractionalTranslation(
          translation: Offset(combinedDx, 0.0),
          transformHitTests: false,
          child: Transform.scale(
            scale: combinedScale,
            alignment: Alignment.center,
            child: FadeTransition(
              opacity: userGesture ? kAlwaysCompleteAnimation : _fadeAnimation,
              child: DecoratedBox(
                decoration: ShapeDecoration(
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(effectiveRadius),
                    side: flightBorder,
                  ),
                ),
                child: ClipRSuperellipse(
                  borderRadius: BorderRadius.circular(effectiveRadius),
                  clipBehavior: effectiveRadius > 0.5 ? Clip.antiAlias : Clip.none,
                  child: DecoratedBox(
                    position: DecorationPosition.foreground,
                    decoration: BoxDecoration(
                      color: outScrimAlpha > 0.002
                          ? Colors.black.withValues(alpha: outScrimAlpha)
                          : Colors.transparent,
                    ),
                    child: cachedChild!,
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

/// Interactive finger-tracking swipe-back transition used under Reduce Motion when
/// the user explicitly initiates an edge back gesture on Pad.
class _PadInteractiveSwipeTransition extends StatefulWidget {
  const _PadInteractiveSwipeTransition({
    required this.animation,
    required this.secondaryAnimation,
    required this.child,
  });

  final Animation<double> animation;
  final Animation<double> secondaryAnimation;
  final Widget child;

  @override
  State<_PadInteractiveSwipeTransition> createState() =>
      _PadInteractiveSwipeTransitionState();
}

class _PadInteractiveSwipeTransitionState extends State<_PadInteractiveSwipeTransition> {
  late Listenable _mergedListenable;

  @override
  void initState() {
    super.initState();
    _mergedListenable = Listenable.merge([widget.animation, widget.secondaryAnimation]);
  }

  @override
  void didUpdateWidget(covariant _PadInteractiveSwipeTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation ||
        oldWidget.secondaryAnimation != widget.secondaryAnimation) {
      _mergedListenable = Listenable.merge([widget.animation, widget.secondaryAnimation]);
    }
  }

  @override
  Widget build(BuildContext context) {
    final rtlSign = Directionality.of(context) == TextDirection.rtl ? -1.0 : 1.0;
    return AnimatedBuilder(
      animation: _mergedListenable,
      child: widget.child,
      builder: (context, cachedChild) {
        final dx = (1.0 - widget.animation.value.clamp(0.0, 1.0)) * rtlSign -
            0.03 * widget.secondaryAnimation.value.clamp(0.0, 1.0) * rtlSign;
        return FractionalTranslation(
          translation: Offset(dx, 0.0),
          transformHitTests: false,
          child: cachedChild,
        );
      },
    );
  }
}

/// Adaptive Apple iPadOS 27 / iOS 27 [PageRoute] with:
/// - `360ms / 300ms` spatial depth transition on Pad / Tablet / Wide Screen
/// - `260ms / 220ms` snappy Cupertino transition on Phone
/// - Built-in interactive left-edge swipe-back gesture on both iPad & Phone!
class GrassBagAdaptivePageRoute<T> extends PageRoute<T> {
  GrassBagAdaptivePageRoute({
    required this.builder,
    super.settings,
    this.maintainState = true,
    super.fullscreenDialog = false,
    this.allowInteractiveSwipeBack = true,
  });

  final WidgetBuilder builder;

  @override
  final bool maintainState;

  final bool allowInteractiveSwipeBack;

  bool get _isPadContext {
    final ctx = navigator?.context;
    if (ctx != null) {
      return GrassBagPageTransitionsBuilder.isPadViewport(ctx);
    }
    final view = WidgetsBinding.instance.platformDispatcher.views.firstOrNull;
    if (view != null && view.devicePixelRatio > 0) {
      final logicalSize = view.physicalSize / view.devicePixelRatio;
      return GrassBagPageTransitionsBuilder.isPadSize(logicalSize);
    }
    return false;
  }

  @override
  Duration get transitionDuration => _isPadContext
      ? GrassBagPageTransitionsBuilder.kPadForwardDuration
      : GrassBagPageTransitionsBuilder.kPhoneForwardDuration;

  @override
  Duration get reverseTransitionDuration => _isPadContext
      ? GrassBagPageTransitionsBuilder.kPadReverseDuration
      : GrassBagPageTransitionsBuilder.kPhoneReverseDuration;

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => null;

  bool get _canInteractivePop {
    if (!allowInteractiveSwipeBack || fullscreenDialog) return false;
    if (isFirst || willHandlePopInternally) return false;
    if (popDisposition == RoutePopDisposition.doNotPop) return false;
    if (animation?.status != AnimationStatus.completed) return false;
    if (secondaryAnimation?.status != AnimationStatus.dismissed) return false;
    if (navigator?.userGestureInProgress == true) return false;
    return defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.android;
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    final result = builder(context);
    return Semantics(
      scopesRoute: true,
      explicitChildNodes: true,
      child: result,
    );
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final transitioned = GrassBagPageTransitionsBuilder.buildAdaptiveTransition(
      route: this,
      context: context,
      animation: animation,
      secondaryAnimation: secondaryAnimation,
      child: child,
    );
    if (!allowInteractiveSwipeBack || fullscreenDialog) {
      return transitioned;
    }
    return _AdaptiveEdgeBackGestureDetector<T>(
      enabledCallback: () => _canInteractivePop,
      onStartPopGesture: () => _AdaptiveBackGestureController<T>(
        navigator: navigator!,
        controller: controller!,
      ),
      child: transitioned,
    );
  }
}

class _AdaptiveBackGestureController<T> {
  _AdaptiveBackGestureController({
    required this.navigator,
    required this.controller,
  }) {
    navigator.didStartUserGesture();
  }

  final NavigatorState navigator;
  final AnimationController controller;

  void dragUpdate(double delta) {
    controller.value = (controller.value - delta).clamp(0.0, 1.0);
  }

  void dragEnd(double velocity) {
    final bool shouldPop;
    if (velocity.abs() >= 1.0) {
      shouldPop = velocity > 0.0;
    } else {
      shouldPop = controller.value <= 0.5;
    }

    if (shouldPop) {
      final remaining = controller.value.clamp(0.0, 1.0);
      final durMs = (remaining * 260.0).clamp(90.0, 260.0).round();
      // Release userGesture lock BEFORE pop() so TransitionRoute finalizes cleanly on dismiss!
      navigator.didStopUserGesture();
      navigator.pop();
      if (controller.isAnimating) {
        controller.animateBack(
          0.0,
          duration: Duration(milliseconds: durMs),
          curve: GrassBagPageTransitionsBuilder.kPadReverseCurve,
        );
      }
      return;
    }

    final remaining = (1.0 - controller.value).clamp(0.0, 1.0);
    final durMs = (remaining * 240.0).clamp(90.0, 240.0).round();
    controller
        .animateTo(
          1.0,
          duration: Duration(milliseconds: durMs),
          curve: GrassBagPageTransitionsBuilder.kPadForwardCurve,
        )
        .whenCompleteOrCancel(() {
      if (navigator.userGestureInProgress) {
        navigator.didStopUserGesture();
      }
    });
  }
}

class _AdaptiveEdgeBackGestureDetector<T> extends StatefulWidget {
  const _AdaptiveEdgeBackGestureDetector({
    required this.enabledCallback,
    required this.onStartPopGesture,
    required this.child,
  });

  final ValueGetter<bool> enabledCallback;
  final ValueGetter<_AdaptiveBackGestureController<T>> onStartPopGesture;
  final Widget child;

  @override
  State<_AdaptiveEdgeBackGestureDetector<T>> createState() =>
      _AdaptiveEdgeBackGestureDetectorState<T>();
}

class _AdaptiveEdgeBackGestureDetectorState<T>
    extends State<_AdaptiveEdgeBackGestureDetector<T>> {
  _AdaptiveBackGestureController<T>? _backGestureController;
  late HorizontalDragGestureRecognizer _recognizer;

  @override
  void initState() {
    super.initState();
    _recognizer = HorizontalDragGestureRecognizer(debugOwner: this)
      ..onStart = _handleDragStart
      ..onUpdate = _handleDragUpdate
      ..onEnd = _handleDragEnd
      ..onCancel = _handleDragCancel;
  }

  @override
  void dispose() {
    _recognizer.dispose();
    super.dispose();
  }

  void _handlePointerDown(PointerDownEvent event) {
    if (!widget.enabledCallback()) return;
    _recognizer.addPointer(event);
  }

  void _handleDragStart(DragStartDetails details) {
    _backGestureController = widget.onStartPopGesture();
  }

  void _handleDragUpdate(DragUpdateDetails details) {
    final width = context.size?.width ?? 1.0;
    if (width <= 0) return;
    final dirSign = Directionality.of(context) == TextDirection.rtl ? -1.0 : 1.0;
    _backGestureController?.dragUpdate((details.primaryDelta ?? 0.0) * dirSign / width);
  }

  void _handleDragEnd(DragEndDetails details) {
    final width = context.size?.width ?? 1.0;
    final dirSign = Directionality.of(context) == TextDirection.rtl ? -1.0 : 1.0;
    final vx = (details.velocity.pixelsPerSecond.dx * dirSign) / math.max(width, 1.0);
    _backGestureController?.dragEnd(vx);
    _backGestureController = null;
  }

  void _handleDragCancel() {
    _backGestureController?.dragEnd(0.0);
    _backGestureController = null;
  }

  @override
  Widget build(BuildContext context) {
    final isRtl = Directionality.of(context) == TextDirection.rtl;
    final dragEdgeWidth = math.max(
      24.0,
      isRtl
          ? MediaQuery.paddingOf(context).right
          : MediaQuery.paddingOf(context).left,
    );
    return Stack(
      fit: StackFit.passthrough,
      children: [
        widget.child,
        PositionedDirectional(
          start: 0,
          width: dragEdgeWidth,
          top: 0,
          bottom: 0,
          child: Listener(
            onPointerDown: _handlePointerDown,
            behavior: HitTestBehavior.translucent,
          ),
        ),
      ],
    );
  }
}

/// Apple iPadOS HIG modal presentation sizing presets for [GrassBagPadSheetRoute].
enum GrassBagPadSheetStyle {
  /// Compact centered Form Sheet (`600pt` max width) for quick forms, host pairing & pickers.
  formSheet(600.0, 740.0),

  /// Generous centered Page Sheet (`820pt` max width) for rich multi-column detail & inspectors.
  pageSheet(820.0, 820.0);

  const GrassBagPadSheetStyle(this.defaultMaxWidth, this.defaultMaxHeight);
  final double defaultMaxWidth;
  final double defaultMaxHeight;
}

/// Golden-ratio centered floating Apple iPadOS 27 Liquid Glass Form Sheet / Page Sheet route
/// for Pad, degrading gracefully to a rounded bottom-anchored sheet on Phone viewports.
///
/// Follows Apple iPadOS HIG modal interaction rules:
/// - Centered Form Sheet (`600pt`) or Page Sheet (`820pt`) with `28pt` continuous superellipse corners;
/// - Real translucent optical Liquid Glass (`GrassBagGlass` / `GrassBagFresnelGlassSurface`) + soft backdrop blur;
/// - Interactive pull-down-to-dismiss grabber handle, tap-outside barrier dismissal, and `Esc` key dismissal!
class GrassBagPadSheetRoute<T> extends PopupRoute<T> {
  GrassBagPadSheetRoute({
    required this.builder,
    this.title,
    this.leading,
    this.trailing,
    this.sheetStyle = GrassBagPadSheetStyle.formSheet,
    double? maxWidth,
    double? maxHeight,
    this.borderRadius = GrassBagPageTransitionsBuilder.kPadSheetCornerRadius,
    this.dismissible = true,
    this.showGrabber = true,
    this.doneLabel,
    this.barrierSemanticsLabel = '关闭浮层',
    this.glassTier,
    super.settings,
  })  : maxWidth = maxWidth ?? sheetStyle.defaultMaxWidth,
        maxHeight = maxHeight ?? sheetStyle.defaultMaxHeight;

  final WidgetBuilder builder;
  final String? title;
  final Widget? leading;
  final Widget? trailing;
  final GrassBagPadSheetStyle sheetStyle;
  final double maxWidth;
  final double maxHeight;
  final double borderRadius;
  final bool dismissible;
  final bool showGrabber;
  final String? doneLabel;
  final String barrierSemanticsLabel;
  final GrassBagGlassTier? glassTier;

  @override
  bool get barrierDismissible => dismissible;

  @override
  String? get barrierLabel => barrierSemanticsLabel;

  @override
  Color? get barrierColor => Colors.transparent;

  @override
  Duration get transitionDuration => GrassBagPageTransitionsBuilder.kPadForwardDuration;

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 260);

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    return builder(context);
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final t = GrassBagTokens.of(context);
    final size = MediaQuery.sizeOf(context);
    final viewPad = MediaQuery.viewPaddingOf(context);
    final isPad = GrassBagPageTransitionsBuilder.isPadSize(size);
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final tier = glassTier ?? resolveAmbientGlassTier(context);
    final reduceTransparency = GlassAccessibilityData.of(context).reduceTransparency ||
        tier == GrassBagGlassTier.solid ||
        highContrast;

    final resolvedMaxW = math.min(maxWidth, math.max(320.0, size.width - 48.0));
    final resolvedMaxH = math.min(
      maxHeight,
      math.max(320.0, size.height - viewPad.top - viewPad.bottom - 56.0),
    );

    final Widget sheetBody = title != null
        ? _PadSheetChromeWrapper(
            title: title!,
            leading: leading,
            trailing: trailing,
            tier: tier,
            showGrabber: showGrabber && dismissible,
            doneLabel: doneLabel,
            child: child,
          )
        : child;

    return CallbackShortcuts(
      bindings: <ShortcutActivator, VoidCallback>{
        if (dismissible)
          const SingleActivator(LogicalKeyboardKey.escape): () {
            Navigator.of(context).maybePop();
          },
      },
      child: Focus(
        autofocus: true,
        child: AnimatedBuilder(
          animation: animation,
          child: RepaintBoundary(child: sheetBody),
          builder: (context, cachedBody) {
        final raw = animation.value.clamp(0.0, 1.0);
        final isReversing = animation.status == AnimationStatus.reverse;
        final curved = reduceMotion
            ? raw
            : (isReversing
                    ? GrassBagPageTransitionsBuilder.kPadReverseCurve
                    : GrassBagPageTransitionsBuilder.kPadForwardCurve)
                .transform(raw);

        final scrimAlpha = (t.isDark ? 0.24 : 0.09) * curved;
        final blurSigma = (!reduceTransparency && curved > 0.02) ? 10.0 * curved : 0.0;

        Widget backdrop = GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: dismissible ? () => Navigator.of(context).maybePop() : null,
          child: ColoredBox(
            color: Colors.black.withValues(alpha: scrimAlpha),
          ),
        );
        if (blurSigma > 0.2) {
          backdrop = BackdropFilter(
            filter: ui.ImageFilter.blur(
              sigmaX: blurSigma,
              sigmaY: blurSigma,
              tileMode: ui.TileMode.clamp,
            ),
            child: backdrop,
          );
        }

        final surfaceRim = highContrast ? t.sepStrong : t.sep;

        if (isPad) {
          final sheetScale = reduceMotion
              ? 1.0
              : ui.lerpDouble(
                  GrassBagPageTransitionsBuilder.kPadSheetStartScale,
                  1.0,
                  curved,
                )!;
          final liftY = reduceMotion ? 0.0 : 18.0 * (1.0 - curved);
          final sheetOpacity = (curved / 0.52).clamp(0.0, 1.0);
          // Clean Apple iPadOS sheet depth:
          // - Dark mode: 0 drop shadow (pure 0.5px optical rim + clean airy barrier).
          // - Light mode: single whisper-light ambient halo (`black @ 0.065`), zero heavy grey stack!
          final List<BoxShadow>? padSheetShadows = t.isDark
              ? null
              : [
                  BoxShadow(
                    color: Colors.black.withValues(
                      alpha: 0.065 * (reduceTransparency ? 1.0 : sheetOpacity),
                    ),
                    blurRadius: 28,
                    spreadRadius: -4,
                    offset: const Offset(0, 10),
                  ),
                ];

          final Widget glassSurface;
          if (reduceTransparency) {
            glassSurface = DecoratedBox(
              key: const ValueKey('grassbag-pad-sheet-outer-deco'),
              decoration: ShapeDecoration(
                color: t.cardSolid,
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(borderRadius),
                  side: BorderSide(color: surfaceRim, width: highContrast ? 1.0 : 0.5),
                ),
                shadows: padSheetShadows,
              ),
              child: ClipRSuperellipse(
                borderRadius: BorderRadius.circular(borderRadius),
                child: Material(
                  type: MaterialType.transparency,
                  child: cachedBody!,
                ),
              ),
            );
          } else {
            // Crisp translucent optical glass sheet with real BackdropFilter blur + single
            // 135° 0.5px Fresnel rim painted by GrassBagFresnelGlassSurface (zero double border,
            // zero outer OpacityLayer over BackdropFilter so Impeller stays razor-sharp mid-flight).
            final isLiquid = tier == GrassBagGlassTier.liquid;
            final baseSheetBlur = isLiquid ? 30.0 : 24.0;
            final sheetBlur = reduceMotion ? baseSheetBlur : baseSheetBlur * curved;
            final baseSheetTint = t.isDark
                ? Color.lerp(t.cardSolid, Colors.black, 0.22)!.withValues(
                    alpha: isLiquid ? 0.62 : 0.76,
                  )
                : Colors.white.withValues(
                    alpha: isLiquid ? 0.70 : 0.84,
                  );
            final sheetTint = baseSheetTint.withValues(
              alpha: baseSheetTint.a * sheetOpacity,
            );
            glassSurface = DecoratedBox(
              key: const ValueKey('grassbag-pad-sheet-outer-deco'),
              decoration: ShapeDecoration(
                shape: RoundedSuperellipseBorder(
                  borderRadius: BorderRadius.circular(borderRadius),
                ),
                shadows: padSheetShadows,
              ),
              child: ClipRSuperellipse(
                borderRadius: BorderRadius.circular(borderRadius),
                child: BackdropFilter(
                  filter: ui.ImageFilter.blur(
                    sigmaX: sheetBlur,
                    sigmaY: sheetBlur,
                    tileMode: ui.TileMode.clamp,
                  ),
                  child: GrassBagFresnelGlassSurface(
                    borderRadius: borderRadius,
                    elevated: false,
                    paintTopSheen: false,
                    tintColor: sheetTint,
                    clipBehavior: Clip.antiAlias,
                    child: Opacity(
                      opacity: sheetOpacity,
                      child: Material(
                        type: MaterialType.transparency,
                        child: cachedBody!,
                      ),
                    ),
                  ),
                ),
              ),
            );
          }

          Widget card = ConstrainedBox(
            key: const ValueKey('grassbag-pad-sheet-surface'),
            constraints: BoxConstraints(
              maxWidth: resolvedMaxW,
              maxHeight: resolvedMaxH,
            ),
            child: dismissible
                ? _PadSheetDragDismissHost(
                    onDismiss: () => Navigator.of(context).maybePop(),
                    child: glassSurface,
                  )
                : glassSurface,
          );

          card = Transform.translate(
            offset: Offset(0, liftY),
            child: Transform.scale(
              scale: sheetScale,
              alignment: Alignment.center,
              child: card,
            ),
          );
          if (reduceTransparency && sheetOpacity < 0.999) {
            card = Opacity(opacity: sheetOpacity, child: card);
          }

          return Stack(
            fit: StackFit.expand,
            children: [
              Positioned.fill(child: backdrop),
              SafeArea(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
                    child: card,
                  ),
                ),
              ),
            ],
          );
        }

        // Phone fallback: smooth bottom-anchored Apple iOS 27 Liquid Glass sheet
        final phoneRadius = math.min(borderRadius, 26.0);
        final phoneTopRadius = BorderRadius.vertical(
          top: Radius.circular(phoneRadius),
        );
        final slideY = reduceMotion ? 0.0 : (1.0 - curved);
        final phoneOpacity = reduceMotion ? curved : 1.0;

        final Widget phoneSurface;
        if (reduceTransparency) {
          phoneSurface = DecoratedBox(
            key: const ValueKey('grassbag-pad-sheet-surface'),
            decoration: ShapeDecoration(
              color: t.cardSolid,
              shape: RoundedSuperellipseBorder(
                borderRadius: phoneTopRadius,
                side: BorderSide(
                  color: surfaceRim,
                  width: highContrast ? 1.0 : 0.5,
                ),
              ),
            ),
            child: ClipRSuperellipse(
              borderRadius: phoneTopRadius,
              child: Material(
                type: MaterialType.transparency,
                child: cachedBody!,
              ),
            ),
          );
        } else {
          final isLiquid = tier == GrassBagGlassTier.liquid;
          final basePhoneBlur = isLiquid ? 28.0 : 22.0;
          final basePhoneTint = t.isDark
              ? Color.lerp(t.cardSolid, Colors.black, 0.22)!.withValues(
                  alpha: isLiquid ? 0.62 : 0.76,
                )
              : Colors.white.withValues(
                  alpha: isLiquid ? 0.70 : 0.84,
                );
          final phoneTint =
              basePhoneTint.withValues(alpha: basePhoneTint.a * phoneOpacity);
          final phoneBlur = basePhoneBlur;
          phoneSurface = ClipRSuperellipse(
            key: const ValueKey('grassbag-pad-sheet-surface'),
            borderRadius: phoneTopRadius,
            child: BackdropFilter(
              filter: ui.ImageFilter.blur(
                sigmaX: phoneBlur,
                sigmaY: phoneBlur,
                tileMode: ui.TileMode.clamp,
              ),
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  Positioned(
                    left: 0,
                    right: 0,
                    top: 0,
                    bottom: -phoneRadius,
                    child: IgnorePointer(
                      child: GrassBagFresnelGlassSurface(
                        borderRadius: phoneRadius,
                        elevated: false,
                        paintTopSheen: false,
                        tintColor: phoneTint,
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                  Opacity(
                    opacity: phoneOpacity,
                    child: Material(
                      type: MaterialType.transparency,
                      child: cachedBody!,
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        Widget phoneSheet = Align(
          alignment: Alignment.bottomCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: size.width,
              maxHeight: size.height * 0.92,
            ),
            child: phoneSurface,
          ),
        );
        if (!reduceMotion && slideY > 0.0005) {
          phoneSheet = FractionalTranslation(
            translation: Offset(0.0, slideY),
            child: phoneSheet,
          );
        } else if (reduceTransparency && reduceMotion && curved < 0.999) {
          phoneSheet = Opacity(opacity: curved, child: phoneSheet);
        }
        return Stack(
          fit: StackFit.expand,
          children: [
            Positioned.fill(child: backdrop),
            phoneSheet,
          ],
        );
      },
        ),
      ),
    );
  }
}

/// Interactive pull-down-to-dismiss wrapper matching Apple iPadOS sheet physics:
/// subtle rubber-band resistance upward, 1:1 follow downward, pop when dragged >= 108pt
/// or flung >= 720px/s, otherwise smooth spring snap-back.
class _PadSheetDragDismissHost extends StatefulWidget {
  const _PadSheetDragDismissHost({
    required this.onDismiss,
    required this.child,
  });

  final VoidCallback onDismiss;
  final Widget child;

  @override
  State<_PadSheetDragDismissHost> createState() => _PadSheetDragDismissHostState();
}

class _PadSheetDragDismissHostState extends State<_PadSheetDragDismissHost>
    with SingleTickerProviderStateMixin {
  late final AnimationController _snapCtrl;
  double _dragOffset = 0.0;
  double _snapStart = 0.0;
  bool _dismissed = false;

  @override
  void initState() {
    super.initState();
    _snapCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 220),
    )..addListener(() {
        setState(() {
          _dragOffset = ui.lerpDouble(_snapStart, 0.0, Curves.easeOutCubic.transform(_snapCtrl.value))!;
        });
      });
  }

  @override
  void dispose() {
    _snapCtrl.dispose();
    super.dispose();
  }

  void _onDragUpdate(DragUpdateDetails d) {
    if (_dismissed) return;
    _snapCtrl.stop();
    final delta = d.primaryDelta ?? 0.0;
    setState(() {
      if (_dragOffset + delta < 0.0) {
        _dragOffset = (_dragOffset + delta * 0.22).clamp(-26.0, 0.0);
      } else {
        _dragOffset = (_dragOffset + delta).clamp(-26.0, 320.0);
      }
    });
  }

  void _onDragEnd(DragEndDetails d) {
    if (_dismissed) return;
    final vy = d.velocity.pixelsPerSecond.dy;
    if (_dragOffset >= 108.0 || vy >= 720.0) {
      _dismissed = true;
      widget.onDismiss();
      return;
    }
    _snapStart = _dragOffset;
    _snapCtrl.forward(from: 0.0);
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      key: const ValueKey('grassbag-pad-sheet-drag-handle'),
      behavior: HitTestBehavior.translucent,
      onVerticalDragUpdate: _onDragUpdate,
      onVerticalDragEnd: _onDragEnd,
      onVerticalDragCancel: () {
        if (_dragOffset != 0.0 && !_dismissed) {
          _snapStart = _dragOffset;
          _snapCtrl.forward(from: 0.0);
        }
      },
      child: Transform.translate(
        offset: Offset(0.0, _dragOffset),
        child: widget.child,
      ),
    );
  }
}

class _PadSheetChromeWrapper extends StatelessWidget {
  const _PadSheetChromeWrapper({
    required this.title,
    this.leading,
    this.trailing,
    required this.tier,
    required this.showGrabber,
    this.doneLabel,
    required this.child,
  });

  final String title;
  final Widget? leading;
  final Widget? trailing;
  final GrassBagGlassTier tier;
  final bool showGrabber;
  final String? doneLabel;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (showGrabber)
          Padding(
            padding: const EdgeInsets.only(top: 9, bottom: 2),
            child: Center(
              child: Container(
                key: const ValueKey('grassbag-pad-sheet-grabber'),
                width: 38,
                height: 4.5,
                decoration: BoxDecoration(
                  color: t.isDark
                      ? Colors.white.withValues(alpha: highContrast ? 0.56 : 0.28)
                      : Colors.black.withValues(alpha: highContrast ? 0.42 : 0.18),
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
          ),
        Padding(
          padding: EdgeInsets.fromLTRB(18, showGrabber ? 6 : 14, 18, 6),
          child: SizedBox(
            height: 42,
            child: GrassBagGlassBarLayer(
              tier: tier,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  if (leading != null)
                    Align(alignment: Alignment.centerLeft, child: leading!),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 68),
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w600,
                        letterSpacing: -0.3,
                        color: t.text,
                      ),
                    ),
                  ),
                  Align(
                    alignment: Alignment.centerRight,
                    child: trailing ??
                        (doneLabel != null
                            ? MouseRegion(
                                cursor: SystemMouseCursors.click,
                                child: GrassBagSpringTap(
                                  onTap: () => Navigator.of(context).maybePop(),
                                  borderRadius: 999,
                                  haptic: true,
                                  child: Builder(
                                    builder: (_) {
                                      final hsl = HSLColor.fromColor(t.primary);
                                      final pillColor = t.isDark
                                          ? hsl
                                              .withLightness(math.min(hsl.lightness, 0.44))
                                              .withSaturation(math.max(hsl.saturation, 0.78))
                                              .toColor()
                                          : t.primary;
                                      return Container(
                                        height: 34,
                                        padding: const EdgeInsets.symmetric(horizontal: 16),
                                        decoration: ShapeDecoration(
                                          color: pillColor,
                                          shape: const StadiumBorder(),
                                        ),
                                        child: Center(
                                          widthFactor: 1.0,
                                          child: Text(
                                            doneLabel!,
                                            maxLines: 1,
                                            style: const TextStyle(
                                              fontSize: 14,
                                              fontWeight: FontWeight.w600,
                                              letterSpacing: -0.15,
                                              color: Colors.white,
                                            ),
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              )
                            : GrassBagGlassCircleButton(
                                icon: CupertinoIcons.xmark,
                                size: 36,
                                iconSize: 15.5,
                                tooltip: '关闭',
                                tier: tier,
                                useOwnLayer: true,
                                onTap: () => Navigator.of(context).maybePop(),
                              )),
                  ),
                ],
              ),
            ),
          ),
        ),
        Flexible(child: child),
      ],
    );
  }
}

/// Convenience helper presenting a golden-ratio floating Liquid Glass Form Sheet or
/// Page Sheet on Pad (and a clean rounded bottom sheet on Phone).
Future<T?> showGrassBagPadSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  String? title,
  Widget? leading,
  Widget? trailing,
  GrassBagPadSheetStyle sheetStyle = GrassBagPadSheetStyle.formSheet,
  double? maxWidth,
  double? maxHeight,
  double borderRadius = GrassBagPageTransitionsBuilder.kPadSheetCornerRadius,
  bool dismissible = true,
  bool showGrabber = true,
  String? doneLabel,
  GrassBagGlassTier? glassTier,
}) {
  return Navigator.of(context).push<T>(
    GrassBagPadSheetRoute<T>(
      builder: builder,
      title: title,
      leading: leading,
      trailing: trailing,
      sheetStyle: sheetStyle,
      maxWidth: maxWidth,
      maxHeight: maxHeight,
      borderRadius: borderRadius,
      dismissible: dismissible,
      showGrabber: showGrabber,
      doneLabel: doneLabel,
      glassTier: glassTier,
    ),
  );
}

/// Silky zero-flicker Pad Split-View detail content switcher (`240ms`, `Curves.easeOutCubic`,
/// `12px` gentle optical glide + crisp fade).
///
/// - When `direction == 0` (switching sidebar categories): subtle vertical `12px` float-in.
/// - When `direction != 0` (drilling into / out of nested detail): directional `±14px` glide.
/// - Outgoing views are wrapped in [IgnorePointer] so rapid clicks never swallow input or flash.
class GrassBagSplitDetailSwitcher extends StatefulWidget {
  const GrassBagSplitDetailSwitcher({
    super.key,
    required this.child,
    this.direction = 0,
    this.duration = const Duration(milliseconds: 220),
    this.reverseDuration = const Duration(milliseconds: 150),
    this.alignment = Alignment.topCenter,
    this.microGlidePx = 12.0,
  });

  final Widget child;
  final int direction;
  final Duration duration;
  final Duration reverseDuration;
  final AlignmentGeometry alignment;
  final double microGlidePx;

  @override
  State<GrassBagSplitDetailSwitcher> createState() =>
      _GrassBagSplitDetailSwitcherState();
}

class _GrassBagSplitDetailSwitcherState extends State<GrassBagSplitDetailSwitcher> {
  late final ValueNotifier<int> _directionNotifier = ValueNotifier<int>(widget.direction);

  @override
  void didUpdateWidget(covariant GrassBagSplitDetailSwitcher oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.direction != widget.direction) {
      _directionNotifier.value = widget.direction;
    }
  }

  @override
  void dispose() {
    _directionNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    return AnimatedSwitcher(
      duration: reduceMotion ? const Duration(milliseconds: 60) : widget.duration,
      reverseDuration:
          reduceMotion ? const Duration(milliseconds: 50) : widget.reverseDuration,
      switchInCurve: Curves.linear,
      switchOutCurve: Curves.linear,
      layoutBuilder: (currentChild, previousChildren) => Stack(
        alignment: widget.alignment,
        fit: StackFit.passthrough,
        clipBehavior: Clip.none,
        children: [
          for (final prev in previousChildren)
            Positioned.fill(
              child: IgnorePointer(child: prev),
            ),
          if (currentChild != null) currentChild,
        ],
      ),
      transitionBuilder: (w, anim) => _SplitDetailGlideTransition(
        animation: anim,
        directionNotifier: _directionNotifier,
        microGlidePx: widget.microGlidePx,
        reduceMotion: reduceMotion,
        child: w,
      ),
      child: widget.child,
    );
  }
}

class _SplitDetailGlideTransition extends StatefulWidget {
  const _SplitDetailGlideTransition({
    required this.animation,
    required this.directionNotifier,
    required this.microGlidePx,
    required this.reduceMotion,
    required this.child,
  });

  final Animation<double> animation;
  final ValueNotifier<int> directionNotifier;
  final double microGlidePx;
  final bool reduceMotion;
  final Widget child;

  @override
  State<_SplitDetailGlideTransition> createState() =>
      _SplitDetailGlideTransitionState();
}

class _SplitDetailGlideTransitionState extends State<_SplitDetailGlideTransition> {
  late CurvedAnimation _glideCurve;
  late CurvedAnimation _fadeCurve;

  @override
  void initState() {
    super.initState();
    _initCurves();
  }

  void _initCurves() {
    _glideCurve = CurvedAnimation(
      parent: widget.animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    _fadeCurve = CurvedAnimation(
      parent: widget.animation,
      curve: const Interval(0.0, 0.85, curve: Curves.easeOutCubic),
      reverseCurve: const Interval(0.15, 1.0, curve: Curves.easeInCubic),
    );
  }

  @override
  void didUpdateWidget(covariant _SplitDetailGlideTransition oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.animation != widget.animation) {
      _glideCurve.dispose();
      _fadeCurve.dispose();
      _initCurves();
    }
  }

  @override
  void dispose() {
    _glideCurve.dispose();
    _fadeCurve.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.reduceMotion) {
      return FadeTransition(opacity: _fadeCurve, child: widget.child);
    }
    return AnimatedBuilder(
      animation: Listenable.merge([_glideCurve, _fadeCurve]),
      child: widget.child,
      builder: (context, cachedChild) {
        final v = _glideCurve.value.clamp(0.0, 1.0);
        final op = _fadeCurve.value.clamp(0.0, 1.0);
        final isExiting = widget.animation.status == AnimationStatus.reverse;
        final dir = widget.directionNotifier.value;

        final Offset delta;
        if (dir == 0) {
          final y = isExiting
              ? -widget.microGlidePx * 0.45 * (1.0 - v)
              : widget.microGlidePx * (1.0 - v);
          delta = Offset(0.0, y);
        } else {
          final sign = dir >= 0 ? 1.0 : -1.0;
          final x = isExiting
              ? -sign * widget.microGlidePx * 0.65 * (1.0 - v)
              : sign * (widget.microGlidePx + 2.0) * (1.0 - v);
          delta = Offset(x, 0.0);
        }

        return Opacity(
          opacity: op,
          child: Transform.translate(
            offset: delta,
            child: cachedChild!,
          ),
        );
      },
    );
  }
}
