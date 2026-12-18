import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';

/// Critically-damped / gently-lively Apple iOS standalone-app launch spring curve.
class _MiniAppLaunchSpringCurve extends Curve {
  _MiniAppLaunchSpringCurve()
      : _sim = SpringSimulation(
          const SpringDescription(mass: 1.0, stiffness: 360.0, damping: 32.0),
          0.0,
          1.0,
          0.0,
        );

  final SpringSimulation _sim;

  @override
  double transformInternal(double t) {
    if (t <= 0.0) return 0.0;
    if (t >= 1.0) return 1.0;
    return _sim.x(t * 0.42).clamp(0.0, 1.02);
  }
}

/// Standalone Apple-App-grade launch transition route for GrassBag Mini-Apps.
///
/// - **Default launch**: gentle spring zoom (`0.94 → 1.0`) + crisp fade-in (~320ms)
///   with subtle rounded-corner morph during transit, settling to zero clip overhead at rest.
/// - **Exit**: smooth reverse scale-down (`1.0 → 0.94`) + fade-out (~260ms).
/// - **Reduce Motion**: strictly honors [MediaQuery.disableAnimationsOf] by degrading to a
///   clean pure fade transition with zero scaling.
/// - **iOS edge swipe-back**: supports interactive right-swipe back from the leading edge
///   when [enableSwipeBack] is `true` and the route is not a fullscreen dialog.
class GrassBagMiniAppRoute<T> extends PageRoute<T> {
  GrassBagMiniAppRoute({
    required this.builder,
    super.settings,
    this.maintainState = true,
    super.fullscreenDialog = false,
    this.enableSwipeBack = true,
    this.launchScaleBegin = 0.94,
  });

  final WidgetBuilder builder;

  @override
  final bool maintainState;

  /// Whether leading-edge interactive iOS swipe-back gesture is enabled.
  final bool enableSwipeBack;

  /// Starting scale for the standalone App spring launch transition (`0.94` default).
  final double launchScaleBegin;

  static final Curve _launchSpringCurve = _MiniAppLaunchSpringCurve();

  @override
  Duration get transitionDuration => const Duration(milliseconds: 320);

  @override
  Duration get reverseTransitionDuration => const Duration(milliseconds: 260);

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => null;

  @override
  bool get opaque => true;

  bool get _popGestureEnabled {
    if (!enableSwipeBack || fullscreenDialog) return false;
    if (isFirst) return false;
    if (willHandlePopInternally) return false;
    if (popDisposition == RoutePopDisposition.doNotPop) return false;
    if (animation == null || animation!.status != AnimationStatus.completed) {
      return false;
    }
    if (secondaryAnimation != null &&
        secondaryAnimation!.status != AnimationStatus.dismissed) {
      return false;
    }
    if (navigator == null || navigator!.userGestureInProgress) return false;
    return true;
  }

  @override
  Widget buildPage(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
  ) {
    return Semantics(
      scopesRoute: true,
      explicitChildNodes: true,
      child: builder(context),
    );
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final bool disableAnimations = MediaQuery.disableAnimationsOf(context);
    final bool linearSwipe = navigator?.userGestureInProgress ?? false;

    Widget transitioned;
    if (disableAnimations) {
      // Accessibility: pure fade with zero scale or spring motion.
      transitioned = FadeTransition(
        opacity: CurvedAnimation(
          parent: animation,
          curve: Curves.linear,
          reverseCurve: Curves.linear,
        ),
        child: child,
      );
    } else if (linearSwipe) {
      // Interactive edge swipe-back slides smoothly horizontally like native iOS.
      transitioned = SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(1.0, 0.0),
          end: Offset.zero,
        ).animate(animation),
        child: child,
      );
    } else {
      final CurvedAnimation scaleAnim = CurvedAnimation(
        parent: animation,
        curve: _launchSpringCurve,
        reverseCurve: Curves.easeInCubic,
      );
      final CurvedAnimation fadeAnim = CurvedAnimation(
        parent: animation,
        curve: const Interval(0.0, 0.62, curve: Curves.easeOut),
        reverseCurve: const Interval(0.25, 1.0, curve: Curves.easeIn),
      );

      transitioned = FadeTransition(
        opacity: fadeAnim,
        child: AnimatedBuilder(
          animation: scaleAnim,
          child: child,
          builder: (ctx, innerChild) {
            final double t = scaleAnim.value;
            final double scale = launchScaleBegin + (1.0 - launchScaleBegin) * t;
            final bool inTransit = animation.status == AnimationStatus.forward ||
                animation.status == AnimationStatus.reverse;
            Widget scaled = Transform.scale(
              scale: scale,
              alignment: Alignment.center,
              child: innerChild,
            );
            if (inTransit) {
              final double cornerRadius = (1.0 - t.clamp(0.0, 1.0)) * 28.0;
              if (cornerRadius > 0.5) {
                scaled = ClipRSuperellipse(
                  borderRadius: BorderRadius.circular(cornerRadius),
                  child: scaled,
                );
              }
            }
            return scaled;
          },
        ),
      );
    }

    if (!enableSwipeBack || fullscreenDialog || disableAnimations) {
      return transitioned;
    }

    return _MiniAppEdgeBackGestureDetector<T>(
      enabledCallback: () => _popGestureEnabled,
      onStartPopGesture: _startPopGesture,
      child: transitioned,
    );
  }

  _MiniAppBackGestureController<T> _startPopGesture() {
    return _MiniAppBackGestureController<T>(
      navigator: navigator!,
      controller: controller!,
    );
  }
}

class _MiniAppBackGestureController<T> {
  _MiniAppBackGestureController({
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
    final bool animateForward;
    if (velocity.abs() >= 1.0) {
      animateForward = velocity <= 0;
    } else {
      animateForward = controller.value > 0.52;
    }

    if (animateForward) {
      final int ms = math.max(
        100,
        ((1.0 - controller.value) * 260).round(),
      );
      controller.animateTo(
        1.0,
        duration: Duration(milliseconds: ms),
        curve: Curves.easeOutCubic,
      );
    } else {
      navigator.pop();
      if (controller.isAnimating) {
        final int ms = math.max(
          100,
          (controller.value * 240).round(),
        );
        controller.animateBack(
          0.0,
          duration: Duration(milliseconds: ms),
          curve: Curves.easeOutCubic,
        );
      }
    }

    if (controller.isAnimating) {
      late final AnimationStatusListener listener;
      listener = (AnimationStatus status) {
        navigator.didStopUserGesture();
        controller.removeStatusListener(listener);
      };
      controller.addStatusListener(listener);
    } else {
      navigator.didStopUserGesture();
    }
  }
}

class _MiniAppEdgeBackGestureDetector<T> extends StatefulWidget {
  const _MiniAppEdgeBackGestureDetector({
    required this.enabledCallback,
    required this.onStartPopGesture,
    required this.child,
  });

  final ValueGetter<bool> enabledCallback;
  final ValueGetter<_MiniAppBackGestureController<T>> onStartPopGesture;
  final Widget child;

  @override
  State<_MiniAppEdgeBackGestureDetector<T>> createState() =>
      _MiniAppEdgeBackGestureDetectorState<T>();
}

class _MiniAppEdgeBackGestureDetectorState<T>
    extends State<_MiniAppEdgeBackGestureDetector<T>> {
  static const double _edgeWidth = 28.0;

  _MiniAppBackGestureController<T>? _backGestureController;
  late final HorizontalDragGestureRecognizer _recognizer;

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
    if (widget.enabledCallback()) {
      _recognizer.addPointer(event);
    }
  }

  void _handleDragStart(DragStartDetails details) {
    _backGestureController = widget.onStartPopGesture();
  }

  void _handleDragUpdate(DragUpdateDetails details) {
    final width = context.size?.width ?? 1.0;
    if (width <= 0) return;
    _backGestureController?.dragUpdate(details.primaryDelta! / width);
  }

  void _handleDragEnd(DragEndDetails details) {
    final width = context.size?.width ?? 1.0;
    final velocity = width > 0 ? details.velocity.pixelsPerSecond.dx / width : 0.0;
    _backGestureController?.dragEnd(velocity);
    _backGestureController = null;
  }

  void _handleDragCancel() {
    _backGestureController?.dragEnd(0.0);
    _backGestureController = null;
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.passthrough,
      children: [
        widget.child,
        PositionedDirectional(
          start: 0,
          width: _edgeWidth,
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
