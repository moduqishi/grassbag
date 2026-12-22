import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

/// Analytical physical spring and Flex elastic interaction engine for GrassBag's
/// Liquid Glass controls, calibrated from `ktiays/UiUi` (MIT License):
/// - `Source/Animation/Spring.cpp` (`duration` + `bounce`, `fromResponse`, `fromSettlingDuration`)
/// - `Source/Interactions/FlexInteraction/FlexInteraction.cpp` & `FlexAnimation.cpp`
/// - `Source/Views/Switch/Internal/SwitchModernVisualElement.cpp`
/// - `Source/Views/Slider/Internal/SliderGlassVisualElement.cpp`
/// - `Source/Views/SegmentedControl/SegmentedControl.cpp`
/// - `Source/AnimationKit/MorphAnimationSettings/MorphAnimationSettings.h`
///
/// Uses exact closed-form analytical spring integration (underdamped, critically
/// damped, and overdamped) with zero per-frame heap allocations and full velocity
/// preservation across mid-flight retargets.
@immutable
class UiUiSpring {
  const UiUiSpring.raw({
    required this.angularFrequency,
    required this.decayConstant,
    this.mass = 1.0,
  });

  /// Constructs a spring from perceptual [duration] (seconds) and [bounce] (`-1..1`),
  /// matching Apple SwiftUI / UiUi `Spring(duration, bounce)`.
  factory UiUiSpring({
    double duration = 0.5,
    double bounce = 0.0,
  }) {
    final safeDuration = duration.clamp(0.01, 10.0);
    double factor = -_tau;
    double ratio = double.infinity;
    if (bounce > -1.0) {
      ratio = 1.0;
      if (bounce < 0.0) {
        ratio = 1.0 / (bounce + 1.0);
      } else if (bounce != 0.0) {
        ratio = 0.0;
        if (bounce <= 1.0) {
          ratio = 1.0 - bounce;
        }
      }
      if (ratio <= 1.0) {
        factor = _tau;
      }
    }
    final omega = math.sqrt((1.0 - ratio * ratio).abs()) * factor / safeDuration;
    final decay = ratio * _tau / safeDuration;
    return UiUiSpring.raw(
      angularFrequency: omega,
      decayConstant: decay,
      mass: 1.0,
    );
  }

  /// Constructs a spring from UIKit/SwiftUI [response] (seconds) and [dampingRatio].
  factory UiUiSpring.fromResponse(double response, double dampingRatio) {
    final safeResponse = response.clamp(0.01, 10.0);
    final safeRatio = dampingRatio.clamp(0.0, 4.0);
    final factor = safeRatio > 1.0 ? -_tau : _tau;
    return UiUiSpring.raw(
      angularFrequency:
          factor * math.sqrt((1.0 - safeRatio * safeRatio).abs()) / safeResponse,
      decayConstant: _tau * safeRatio / safeResponse,
      mass: 1.0,
    );
  }

  /// Constructs a spring from physical [mass], [stiffness], and [damping].
  factory UiUiSpring.fromPhysical({
    double mass = 1.0,
    required double stiffness,
    required double damping,
    bool allowOverdamping = false,
  }) {
    final m = math.max(mass, 1e-6);
    final k = math.max(stiffness, 1e-6);
    final c = math.max(damping, 0.0);
    final naturalFrequency = math.sqrt(k / m);
    final decay = c / (2.0 * m);
    if (decay > naturalFrequency && !allowOverdamping) {
      return UiUiSpring.raw(
        angularFrequency: 0.0,
        decayConstant: naturalFrequency,
        mass: m,
      );
    }
    final oscillation = math.sqrt((k / m - decay * decay).abs());
    return UiUiSpring.raw(
      angularFrequency: decay > naturalFrequency ? -oscillation : oscillation,
      decayConstant: decay,
      mass: m,
    );
  }

  /// Solves for the exact spring that settles within [epsilon] in [settlingDuration]
  /// seconds at [dampingRatio], using UiUi's Newton-Raphson solver.
  factory UiUiSpring.fromSettlingDuration(
    double settlingDuration,
    double dampingRatio, {
    double epsilon = 0.001,
  }) {
    final ratio = dampingRatio.clamp(1e-6, 1.0);
    final duration = settlingDuration.clamp(0.01, 10.0);
    final eps = epsilon.clamp(1e-7, 0.5);
    final sine = math.sqrt(math.max(0.0, 1.0 - ratio * ratio));
    final dampedTime = duration * ratio;

    double residual(double omega) {
      if (ratio >= 1.0 - 1e-9) {
        final threshold = omega < 0.0 ? -eps : eps;
        final arg = duration * omega;
        return math.exp(-arg) * (arg + 1.0) - threshold;
      }
      return eps - ((ratio / sine) * math.exp(-dampedTime * omega)).abs();
    }

    double derivative(double omega) {
      if (ratio >= 1.0 - 1e-9) {
        return -duration * duration * omega * math.exp(-duration * omega);
      }
      return (ratio * ratio * duration / sine) * math.exp(-dampedTime * omega);
    }

    double? findRoot(double initialMultiplier, int maxIterations) {
      var current = initialMultiplier / duration;
      var previousStep = 0.0;
      var result = current;
      for (var step = 0; step < maxIterations; step++) {
        final d = derivative(current);
        if (d.abs() < 1e-12) return null;
        final next = current - residual(current) / d;
        result = next;
        if (!next.isFinite) return null;
        if (step >= 2 && (next - current).abs() <= eps) {
          return previousStep <= eps * 1e5 ? result : null;
        }
        previousStep = current - next;
        current = next;
      }
      return result;
    }

    final root = findRoot(5.0, 12) ?? findRoot(1.0, 20) ?? (5.0 / duration);
    final safeRoot = root.isFinite && root > 0.0 ? root : (5.0 / duration);
    return UiUiSpring.raw(
      angularFrequency: safeRoot * sine,
      decayConstant: safeRoot * ratio,
      mass: 1.0,
    );
  }

  /// Critically damped smooth spring (`bounce = 0.0 + extraBounce`).
  factory UiUiSpring.smooth({
    double duration = 0.5,
    double extraBounce = 0.0,
  }) =>
      UiUiSpring(duration: duration, bounce: extraBounce);

  /// Crisp snappy spring (`bounce = 0.15 + extraBounce`).
  factory UiUiSpring.snappy({
    double duration = 0.5,
    double extraBounce = 0.0,
  }) =>
      UiUiSpring(duration: duration, bounce: 0.15 + extraBounce);

  /// Lively bouncy spring (`bounce = 0.30 + extraBounce`).
  factory UiUiSpring.bouncy({
    double duration = 0.5,
    double extraBounce = 0.0,
  }) =>
      UiUiSpring(duration: duration, bounce: 0.30 + extraBounce);

  static const double _tau = 2.0 * math.pi;

  /// Positive for underdamped oscillation, `0` for critical damping, negative for overdamping.
  final double angularFrequency;
  final double decayConstant;
  final double mass;

  double get stiffness =>
      mass * (angularFrequency * angularFrequency.abs() + decayConstant * decayConstant);

  double get damping => decayConstant * 2.0 * mass;

  double get response {
    final sq = decayConstant * decayConstant + angularFrequency * angularFrequency.abs();
    return sq > 0.0 ? _tau / math.sqrt(sq) : double.infinity;
  }

  double get duration => response;

  double get dampingRatio => decayConstant * response / _tau;

  double get bounce {
    final halfDecay = decayConstant * 0.5;
    final decaySq = decayConstant * decayConstant;
    final freqSq = angularFrequency * angularFrequency;
    if (angularFrequency >= 0.0) {
      final period = -_tau / math.sqrt(freqSq + decaySq);
      return period * halfDecay / math.pi + 1.0;
    }
    final period = _tau / math.sqrt(math.max(1e-12, decaySq - freqSq));
    return 1.0 / (period * halfDecay / math.pi) - 1.0;
  }

  /// Converts this spring into Flutter's [SpringDescription] for [SpringSimulation].
  SpringDescription toSpringDescription() => SpringDescription(
        mass: mass,
        stiffness: stiffness,
        damping: damping,
      );

  /// Evaluates displacement starting from 0 toward [target] at [time] seconds.
  double value(
    double target,
    double time, {
    double initialVelocity = 0.0,
  }) {
    if (time <= 0.0) return 0.0;
    if (angularFrequency > 0.0) {
      final angle = angularFrequency * time;
      final displacement =
          (target * decayConstant - initialVelocity) * (math.sin(angle) / angularFrequency) +
              target * math.cos(angle);
      return target - displacement * math.exp(-decayConstant * time);
    }
    if (angularFrequency < 0.0) {
      final slow = -angularFrequency - decayConstant;
      final exp1 = math.exp(slow * time);
      final exp2 = math.exp((angularFrequency - decayConstant) * time);
      final factor = (decayConstant - angularFrequency) * exp1 + slow * exp2;
      return target * (factor / (angularFrequency * 2.0) + 1.0) -
          initialVelocity * ((exp1 - exp2) / (angularFrequency * 2.0));
    }
    final displacement = target + (target * decayConstant - initialVelocity) * time;
    return target - displacement * math.exp(-decayConstant * time);
  }

  /// Evaluates velocity at [time] seconds starting from 0 toward [target].
  double velocity(
    double target,
    double time, {
    double initialVelocity = 0.0,
  }) {
    if (time <= 0.0) return initialVelocity;
    if (angularFrequency > 0.0) {
      final exponential = math.exp(-decayConstant * time);
      final sine = math.sin(angularFrequency * time);
      final cosine = math.cos(angularFrequency * time);
      final targetTerm =
          target * ((angularFrequency * sine + decayConstant * cosine) * exponential);
      final factor =
          (decayConstant * sine - angularFrequency * cosine) * exponential / angularFrequency;
      return (target * decayConstant - initialVelocity) * factor + targetTerm;
    }
    if (angularFrequency < 0.0) {
      final slow = -angularFrequency - decayConstant;
      final fast = angularFrequency - decayConstant;
      final term1 = slow * math.exp(slow * time);
      final term2 = fast * math.exp(fast * time);
      final factor = ((decayConstant - angularFrequency) * term1 + slow * term2) /
          (angularFrequency * 2.0);
      return target * factor - initialVelocity * ((term1 - term2) / (angularFrequency * 2.0));
    }
    final exponential = math.exp(-decayConstant * time);
    return (target * decayConstant - initialVelocity) * ((decayConstant * time - 1.0) * exponential) +
        target * (decayConstant * exponential);
  }

  /// Estimates settling time in seconds within [epsilon] (matching UiUi `Spring::settlingDuration`).
  double settlingDuration({
    double target = 1.0,
    double initialVelocity = 0.0,
    double epsilon = 0.001,
  }) {
    if (decayConstant <= 0.0) return double.infinity;
    if (angularFrequency <= 0.0) {
      var bestTime = -1.0;
      var time = 0.0;
      var bestDistance = double.infinity;
      for (var i = 0; i < 1024; i++) {
        final distance = (value(target, time, initialVelocity: initialVelocity) - target).abs();
        if (!distance.isFinite) break;
        if (bestDistance >= epsilon) {
          if (distance < bestDistance) {
            bestTime = time;
            bestDistance = distance;
          }
        } else if (distance >= epsilon) {
          bestDistance = double.infinity;
        } else if (time - bestTime > 1.0) {
          return bestTime;
        }
        time += 0.1;
      }
      return bestTime >= 0.0 ? bestTime : 0.0;
    }
    final diff = (target * decayConstant - initialVelocity).abs();
    final magnitude = diff + target.abs();
    if (magnitude <= epsilon) return 0.0;
    return math.max(0.0, -math.log(epsilon / magnitude) / decayConstant);
  }

  @override
  bool operator ==(Object other) =>
      other is UiUiSpring &&
      other.angularFrequency == angularFrequency &&
      other.decayConstant == decayConstant &&
      other.mass == mass;

  @override
  int get hashCode => Object.hash(angularFrequency, decayConstant, mass);
}

/// Reusable zero-allocation scalar spring channel driven by exact analytical [UiUiSpring] steps.
class UiUiSpringChannel {
  UiUiSpringChannel({
    required double initialValue,
    required this.spring,
  })  : position = initialValue,
        target = initialValue;

  double position;
  double velocity = 0.0;
  double target;
  UiUiSpring spring;

  /// Retargets this channel while preserving current position & velocity, optionally
  /// injecting UiUi's `retargetImpulse * stiffness` velocity kick.
  bool retarget(
    double nextTarget, {
    UiUiSpring? spring,
    double retargetImpulse = 0.0,
  }) {
    if (spring != null) {
      this.spring = spring;
    }
    if (nextTarget == target) return false;
    if (retargetImpulse > 0.0) {
      velocity += (nextTarget - target) * (retargetImpulse * this.spring.stiffness);
    }
    target = nextTarget;
    return true;
  }

  /// Immediately snaps to [value] with zero velocity.
  void snap(double value) {
    position = value;
    target = value;
    velocity = 0.0;
  }

  /// Advances analytically by [dt] seconds and returns `true` when settled cleanly on [target].
  bool advance(
    double dt, {
    double posEps = 1e-4,
    double velEps = 1e-3,
  }) {
    if (dt > 0.0) {
      final delta = target - position;
      final nextVel = spring.velocity(delta, dt, initialVelocity: velocity);
      final deltaVal = spring.value(delta, dt, initialVelocity: velocity);
      position += deltaVal;
      velocity = nextVel;
    }
    final rests = (position - target).abs() <= posEps && velocity.abs() <= velEps;
    if (rests) {
      position = target;
      velocity = 0.0;
    }
    return rests;
  }

  bool isSettled({double posEps = 1e-4, double velEps = 1e-3}) =>
      (position - target).abs() <= posEps && velocity.abs() <= velEps;
}

/// Control-calibrated spring constants directly aligned with `ktiays/UiUi`.
abstract final class UiUiGlassSprings {
  /// Touch glow fast rise (`Spring::fromResponse(0.10, 1.0)`).
  static final UiUiSpring glowRise = UiUiSpring.fromResponse(0.10, 1.0);

  /// Touch glow graceful dissipation (`Spring::fromResponse(0.42, 1.0)`).
  static final UiUiSpring glowFade = UiUiSpring.fromResponse(0.42, 1.0);

  /// Touch spotlight center tracking (`Spring::fromResponse(0.15, 1.0)`).
  static final UiUiSpring glowTrack = UiUiSpring.fromResponse(0.15, 1.0);

  /// Switch well color/position transition (`SwitchModernVisualElement.cpp`).
  static UiUiSpring switchWell(bool towardOn) =>
      UiUiSpring.fromResponse(towardOn ? 0.68 : 0.40, 1.0);

  /// Slider programmatic value settle (`SliderGlassVisualElement.cpp`).
  static final UiUiSpring sliderProgrammatic = UiUiSpring.fromResponse(0.40, 0.80);

  /// Slider interactive pan follow (`SliderGlassVisualElement.cpp`).
  static final UiUiSpring sliderPan = UiUiSpring.fromResponse(0.40, 1.0);

  /// Slider press lift scale (`SliderGlassVisualElement.cpp`).
  static final UiUiSpring sliderPressScale = UiUiSpring.fromResponse(0.80, 0.90);

  /// Segmented control selection settle (`SegmentedControl.cpp`).
  static final UiUiSpring segmentedCenter = UiUiSpring.fromResponse(0.40, 0.85);

  /// Segmented control active drag follow (`SegmentedControl.cpp`).
  static final UiUiSpring segmentedDragged = UiUiSpring.fromResponse(0.20, 0.85);

  /// Liquid morph eject/absorb springs (`MorphAnimationSettings.h`, `speed = 0.7`).
  static final UiUiSpring morphEject = UiUiSpring.fromResponse(0.50 * 0.7, 0.75);
  static final UiUiSpring morphAbsorb = UiUiSpring.fromResponse(0.70 * 0.7, 0.80);

  /// UiUi `SliderGlassVisualElement.cpp` over-drag rubberband curve (`stretchLimit=12pt, coeff=0.55`).
  static double rubberband(
    double rawU,
    double trackLength, {
    double stretchLimit = 12.0,
    double coefficient = 0.55,
  }) {
    if (trackLength <= 0.0) return rawU.clamp(0.0, 1.0);
    final s = stretchLimit / trackLength;
    if (rawU > 1.0) {
      final excess = rawU - 1.0;
      return 1.0 + s * (1.0 - 1.0 / (coefficient * (excess / s) + 1.0));
    }
    if (rawU < 0.0) {
      final excess = -rawU;
      return -s * (1.0 - 1.0 / (coefficient * (excess / s) + 1.0));
    }
    return rawU;
  }
}

/// Flex elastic interaction variants matching `UiUi/Include/UiUi/Interactions/FlexInteraction`.
enum UiUiFlexVariant {
  automatic,
  ultraSmall,
  small,
  large,
  liquidLens,
  smallLoupe,
  loupe,
  menu,
}

/// Size-adaptive elastic deformation specification from `UiUi/FlexInteraction.cpp`.
@immutable
class UiUiFlexSpec {
  const UiUiFlexSpec({
    required this.lift,
    required this.threshold,
    required this.movement,
    required this.minimum,
    required this.maximum,
    required this.response,
    required this.damping,
    required this.trackingResponse,
    required this.trackingDamping,
    required this.bigGlow,
    required this.littleGlow,
    required this.retargetImpulse,
  });

  final double lift;
  final double threshold;
  final double movement;
  final double minimum;
  final double maximum;
  final double response;
  final double damping;
  final double trackingResponse;
  final double trackingDamping;
  final double bigGlow;
  final double littleGlow;
  final double retargetImpulse;

  /// Resolves the exact size-interpolated Flex specification for [size].
  factory UiUiFlexSpec.forSize(
    Size size, {
    UiUiFlexVariant variant = UiUiFlexVariant.automatic,
  }) {
    final w = math.max(size.width, 1.0);
    final h = math.max(size.height, 1.0);
    final minDim = math.min(w, h);
    final maxDim = math.max(w, h);

    if (variant == UiUiFlexVariant.loupe ||
        variant == UiUiFlexVariant.liquidLens ||
        variant == UiUiFlexVariant.smallLoupe) {
      final t = variant == UiUiFlexVariant.loupe
          ? 1.0
          : (variant == UiUiFlexVariant.smallLoupe
              ? 0.0
              : ((minDim - 37.0) / 33.0).clamp(0.0, 1.0));
      return UiUiFlexSpec(
        lift: 0.0,
        threshold: variant == UiUiFlexVariant.smallLoupe ? 6000.0 : 0.0,
        movement: _lerp(10.0, 100.0, t),
        minimum: _lerp(0.90, 0.75, t),
        maximum: _lerp(1.10, 1.15, t),
        response: _lerp(0.444, 0.50, t),
        damping: _lerp(0.56, 1.0, t),
        trackingResponse: _lerp(0.444, 0.50, t),
        trackingDamping: _lerp(0.56, 0.90, t),
        bigGlow: 0.0,
        littleGlow: 0.0,
        retargetImpulse: variant == UiUiFlexVariant.smallLoupe ? 0.032 : 0.0,
      );
    }

    if (variant == UiUiFlexVariant.menu) {
      return const UiUiFlexSpec(
        lift: 0.0,
        threshold: 6000.0,
        movement: 5.0,
        minimum: 0.90,
        maximum: 1.10,
        response: 0.60,
        damping: 0.50,
        trackingResponse: 0.15,
        trackingDamping: 0.50,
        bigGlow: 0.0,
        littleGlow: 0.50,
        retargetImpulse: 0.016,
      );
    }

    if (variant == UiUiFlexVariant.ultraSmall ||
        (variant == UiUiFlexVariant.automatic && maxDim < 120.0)) {
      // Refined Apple-calibrated lift & crisp controlled damping so compact circular
      // toolbar buttons feel buoyant and responsive without rubbery over-oscillation.
      return const UiUiFlexSpec(
        lift: 5.5,
        threshold: 2200.0,
        movement: 10.0,
        minimum: 0.92,
        maximum: 1.10,
        response: 0.34,
        damping: 0.62,
        trackingResponse: 0.22,
        trackingDamping: 0.72,
        bigGlow: 0.85,
        littleGlow: 1.0,
        retargetImpulse: 0.012,
      );
    }

    final t = variant == UiUiFlexVariant.large
        ? 1.0
        : (variant == UiUiFlexVariant.small
            ? 0.0
            : ((minDim - 44.0) / 116.0).clamp(0.0, 1.0));
    final springT = variant == UiUiFlexVariant.large
        ? 1.0
        : (variant == UiUiFlexVariant.small
            ? 0.0
            : ((maxDim - 44.0) / 116.0).clamp(0.0, 1.0));

    return UiUiFlexSpec(
      lift: _lerp(7.5, 3.2, t),
      threshold: _lerp(5600.0, 22000.0, t),
      movement: _lerp(10.0, 5.0, t),
      minimum: 0.92,
      maximum: 1.10,
      response: _lerp(0.36, 0.34, springT),
      damping: _lerp(0.64, 0.76, springT),
      trackingResponse: _lerp(0.24, 0.29, springT),
      trackingDamping: 0.72,
      bigGlow: _lerp(0.85, 0.15, t),
      littleGlow: _lerp(0.45, 0.28, t),
      retargetImpulse: 0.010,
    );
  }

  UiUiSpring spring({required bool tracking}) => UiUiSpring.fromResponse(
        tracking ? trackingResponse : response,
        tracking ? trackingDamping : damping,
      );

  static double _lerp(double a, double b, double t) => a + (b - a) * t;
}

/// Target deformation output from [UiUiFlexSolver.computeTarget].
@immutable
class UiUiFlexTarget {
  const UiUiFlexTarget({
    this.scaleX = 1.0,
    this.scaleY = 1.0,
    this.translationX = 0.0,
    this.translationY = 0.0,
    this.active = false,
  });

  static const UiUiFlexTarget identity = UiUiFlexTarget();

  final double scaleX;
  final double scaleY;
  final double translationX;
  final double translationY;
  final bool active;
}

/// Stateless Flex elastic deformation solver matching `UiUi/FlexInteraction.cpp`.
abstract final class UiUiFlexSolver {
  static double _tanh(double x) {
    final c = x.clamp(-8.0, 8.0);
    final e2x = math.exp(2.0 * c);
    return (e2x - 1.0) / (e2x + 1.0);
  }

  /// UiUi `softLimit`: smooth hyperbolic-tangent rubberband outside `[lower, upper]`.
  static double softLimit(double value, double lower, double upper) {
    if (upper <= lower) return lower;
    final tail = (upper - lower) / 3.0;
    if (value < lower) {
      return lower + tail * _tanh(0.55 * (value - lower) / tail);
    }
    if (value > upper) {
      return upper + tail * _tanh(0.55 * (value - upper) / tail);
    }
    return value;
  }

  /// Computes target anisotropic scale (`scaleX`, `scaleY`) and magnetic translation
  /// for a pressed glass control of [size] dragged by [translation].
  static UiUiFlexTarget computeTarget({
    required Size size,
    required bool active,
    Offset translation = Offset.zero,
    Offset? internalTranslation,
    UiUiFlexVariant variant = UiUiFlexVariant.automatic,
    bool liftEnabled = true,
    bool flexEnabled = true,
  }) {
    if (!active ||
        size.width <= 0.0 ||
        size.height <= 0.0 ||
        !size.width.isFinite ||
        !size.height.isFinite) {
      return UiUiFlexTarget.identity;
    }

    final spec = UiUiFlexSpec.forSize(size, variant: variant);
    final maxDim = math.max(size.width, size.height);
    // Keep lift refined & proportional (capped at +8.5% on compact orbs, ~+3.5% on wide pills).
    final rawLift = liftEnabled ? 1.0 + math.min(spec.lift / maxDim, 0.085) : 1.0;
    var sx = rawLift;
    var sy = rawLift;
    var tx = 0.0;
    var ty = 0.0;

    if (flexEnabled && spec.threshold > 0.0) {
      final internal = internalTranslation ?? translation;
      double amount(double total, double inside, double dim) {
        final weight = variant == UiUiFlexVariant.menu ? (40.0 / math.max(dim, 1.0)) : 0.25;
        return (total.abs() - inside.abs() + inside.abs() * weight) / spec.threshold;
      }

      final x = amount(translation.dx, internal.dx, size.width);
      final y = amount(translation.dy, internal.dy, size.height);
      // Volume-preserving anisotropic squash & stretch: pulling along X elongates X and
      // subtly narrows Y, matching Apple's liquid droplet feel!
      sx = softLimit(sx + x - y, spec.minimum, spec.maximum);
      sy = softLimit(sy + y - x, spec.minimum, spec.maximum);

      final maxShift = math.min(spec.movement, math.min(size.width, size.height) * 0.22);
      final rawTx = size.width * (translation.dx >= 0.0 ? x : -x);
      final rawTy = size.height * (translation.dy >= 0.0 ? y : -y);
      tx = softLimit(rawTx, -maxShift, maxShift);
      ty = softLimit(rawTy, -maxShift, maxShift);
    }

    return UiUiFlexTarget(
      scaleX: sx,
      scaleY: sy,
      translationX: tx,
      translationY: ty,
      active: true,
    );
  }
}

/// Zero-allocation multi-channel Flex + Glow spring animator for interactive Liquid Glass
/// controls (buttons, pills, orbs, and surfaces).
class UiUiFlexAnimator {
  UiUiFlexAnimator({UiUiFlexVariant variant = UiUiFlexVariant.automatic})
      : _variant = variant,
        _scaleX = UiUiSpringChannel(
          initialValue: 1.0,
          spring: UiUiSpring.fromResponse(0.34, 0.64),
        ),
        _scaleY = UiUiSpringChannel(
          initialValue: 1.0,
          spring: UiUiSpring.fromResponse(0.34, 0.64),
        ),
        _tx = UiUiSpringChannel(
          initialValue: 0.0,
          spring: UiUiSpring.fromResponse(0.34, 0.64),
        ),
        _ty = UiUiSpringChannel(
          initialValue: 0.0,
          spring: UiUiSpring.fromResponse(0.34, 0.64),
        ),
        _glow = UiUiSpringChannel(
          initialValue: 0.0,
          spring: UiUiGlassSprings.glowRise,
        ),
        _glowX = UiUiSpringChannel(
          initialValue: 0.0,
          spring: UiUiGlassSprings.glowTrack,
        ),
        _glowY = UiUiSpringChannel(
          initialValue: 0.0,
          spring: UiUiGlassSprings.glowTrack,
        );

  final UiUiFlexVariant _variant;
  final UiUiSpringChannel _scaleX;
  final UiUiSpringChannel _scaleY;
  final UiUiSpringChannel _tx;
  final UiUiSpringChannel _ty;
  final UiUiSpringChannel _glow;
  final UiUiSpringChannel _glowX;
  final UiUiSpringChannel _glowY;

  double get scaleX => _scaleX.position;
  double get scaleY => _scaleY.position;
  double get translationX => _tx.position;
  double get translationY => _ty.position;
  double get glowOpacity => _glow.position.clamp(0.0, 1.0);
  Offset get glowPosition => Offset(_glowX.position, _glowY.position);

  bool get isAtRest =>
      (_scaleX.position - 1.0).abs() < 0.0005 &&
      (_scaleY.position - 1.0).abs() < 0.0005 &&
      _tx.position.abs() < 0.02 &&
      _ty.position.abs() < 0.02 &&
      _glow.position.abs() < 0.002;

  /// Snaps every spring channel cleanly to rest (used for `MediaQuery.disableAnimations`
  /// and disabled/cancelled states).
  void snapToRest() {
    _scaleX.snap(1.0);
    _scaleY.snap(1.0);
    _tx.snap(0.0);
    _ty.snap(0.0);
    _glow.snap(0.0);
  }

  /// Begins contact at [localTouch] on a control of [size].
  void engage({
    required Size size,
    required Offset localTouch,
    bool liftEnabled = true,
    bool flexEnabled = true,
    bool reduceMotion = false,
  }) {
    _glowX.snap(localTouch.dx);
    _glowY.snap(localTouch.dy);
    if (reduceMotion) {
      snapToRest();
      return;
    }
    final spec = UiUiFlexSpec.forSize(size, variant: _variant);
    final spring = spec.spring(tracking: true);
    final target = UiUiFlexSolver.computeTarget(
      size: size,
      active: true,
      variant: _variant,
      liftEnabled: liftEnabled,
      flexEnabled: flexEnabled,
    );
    _scaleX.retarget(target.scaleX, spring: spring, retargetImpulse: spec.retargetImpulse);
    _scaleY.retarget(target.scaleY, spring: spring, retargetImpulse: spec.retargetImpulse);
    _tx.retarget(target.translationX, spring: spring);
    _ty.retarget(target.translationY, spring: spring);
    _glow.retarget(1.0, spring: UiUiGlassSprings.glowRise);
  }

  /// Updates touch drag deformation & spring-tracked localized glow position.
  void track({
    required Size size,
    required Offset localTouch,
    required Offset translation,
    Offset? internalTranslation,
    bool liftEnabled = true,
    bool flexEnabled = true,
    bool reduceMotion = false,
  }) {
    if (reduceMotion) return;
    final spec = UiUiFlexSpec.forSize(size, variant: _variant);
    final spring = spec.spring(tracking: true);
    final target = UiUiFlexSolver.computeTarget(
      size: size,
      active: true,
      translation: translation,
      internalTranslation: internalTranslation,
      variant: _variant,
      liftEnabled: liftEnabled,
      flexEnabled: flexEnabled,
    );
    _scaleX.retarget(target.scaleX, spring: spring);
    _scaleY.retarget(target.scaleY, spring: spring);
    _tx.retarget(target.translationX, spring: spring);
    _ty.retarget(target.translationY, spring: spring);
    _glowX.retarget(localTouch.dx, spring: UiUiGlassSprings.glowTrack);
    _glowY.retarget(localTouch.dy, spring: UiUiGlassSprings.glowTrack);
  }

  /// Releases contact back to rest with optional fling velocity handoff.
  void release({
    required Size size,
    Offset velocity = Offset.zero,
    bool reduceMotion = false,
  }) {
    if (reduceMotion) {
      snapToRest();
      return;
    }
    final spec = UiUiFlexSpec.forSize(size, variant: _variant);
    final spring = spec.spring(tracking: false);
    _scaleX.retarget(1.0, spring: spring);
    _scaleY.retarget(1.0, spring: spring);
    _tx.velocity += (velocity.dx * 0.16).clamp(-220.0, 220.0);
    _ty.velocity += (velocity.dy * 0.16).clamp(-220.0, 220.0);
    _tx.retarget(0.0, spring: spring);
    _ty.retarget(0.0, spring: spring);
    _glow.retarget(0.0, spring: UiUiGlassSprings.glowFade);
  }

  /// Triggers a brisk tactile velocity impulse for short taps inside scrollables.
  void quickPulse({
    required Size size,
    required Offset localTouch,
    bool reduceMotion = false,
  }) {
    _glowX.snap(localTouch.dx);
    _glowY.snap(localTouch.dy);
    if (reduceMotion) {
      snapToRest();
      return;
    }
    final spec = UiUiFlexSpec.forSize(size, variant: _variant);
    final spring = spec.spring(tracking: false);
    final liftDelta = math.min(spec.lift / math.max(size.width, size.height), 0.085);
    _scaleX.spring = spring;
    _scaleY.spring = spring;
    _scaleX.target = 1.0;
    _scaleY.target = 1.0;
    _scaleX.velocity = liftDelta * 11.5;
    _scaleY.velocity = liftDelta * 11.5;
    _glow.spring = UiUiGlassSprings.glowFade;
    _glow.target = 0.0;
    _glow.velocity = 7.5;
  }

  /// Advances all channels analytically by [dt] seconds. Returns `true` when every
  /// channel has cleanly settled at its target.
  bool advance(double dt) {
    final sx = _scaleX.advance(dt, posEps: 1e-4, velEps: 1e-3);
    final sy = _scaleY.advance(dt, posEps: 1e-4, velEps: 1e-3);
    final tx = _tx.advance(dt, posEps: 0.02, velEps: 0.1);
    final ty = _ty.advance(dt, posEps: 0.02, velEps: 0.1);
    final g = _glow.advance(dt, posEps: 0.001, velEps: 0.005);
    final gx = _glowX.advance(dt, posEps: 0.05, velEps: 0.2);
    final gy = _glowY.advance(dt, posEps: 0.05, velEps: 0.2);
    return sx && sy && tx && ty && g && gx && gy;
  }
}
