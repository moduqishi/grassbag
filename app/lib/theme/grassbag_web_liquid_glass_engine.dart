import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show ValueListenable, kIsWeb, visibleForTesting;
import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import 'android_glass_tuning.dart';
import 'grassbag_theme.dart';
import 'kyant_liquid_glass.dart';

/// Tracks when [GrassBagWebBackdropController] is building an offscreen backdrop
/// snapshot scene so [_WebGlassExcludeLayer] omits floating glass surfaces (and
/// their foregrounds/shadows) from the captured backdrop — completely eliminating
/// glass-on-glass self-capture feedback loops with zero widget repaints!
abstract final class GrassBagWebBackdropCaptureContext {
  static bool _isCapturing = false;
  static bool get isCapturing => _isCapturing;
}

/// Immutable captured backdrop texture snapshot shared by all optical glass
/// surfaces inside (or overlaid above) a [GrassBagWebBackdropScope].
class GrassBagWebBackdropSnapshot {
  GrassBagWebBackdropSnapshot({
    required this.image,
    required this.hostGlobalOrigin,
    required this.hostLogicalSize,
    required this.generation,
  });

  final ui.Image image;
  final Offset hostGlobalOrigin;
  final Size hostLogicalSize;
  final int generation;

  bool _disposed = false;
  bool _imageReleased = false;

  /// Whether this snapshot has been invalidated by its owning controller.
  bool get isDisposed => _disposed;

  /// Marks this snapshot invalid immediately so no new paint pass can bind
  /// [image] to a shader sampler while in-flight rasterization finishes.
  void markDisposed() {
    _disposed = true;
  }

  /// Marks this snapshot disposed and releases the underlying GPU [ui.Image]
  /// safely (idempotent across debug and release builds).
  void disposeImage() {
    _disposed = true;
    if (_imageReleased) return;
    _imageReleased = true;
    var alreadyDisposed = false;
    assert(() {
      try {
        alreadyDisposed = image.debugDisposed;
      } catch (_) {
        alreadyDisposed = true;
      }
      return true;
    }());
    if (!alreadyDisposed) {
      try {
        image.dispose();
      } catch (_) {}
    }
  }

  bool get isValid {
    if (_disposed) return false;
    if (hostLogicalSize.width <= 1.0 || hostLogicalSize.height <= 1.0) {
      return false;
    }
    var debugDisposed = false;
    assert(() {
      try {
        debugDisposed = image.debugDisposed;
      } catch (_) {
        debugDisposed = true;
      }
      return true;
    }());
    if (debugDisposed) return false;
    try {
      return image.width > 1 && image.height > 1;
    } catch (_) {
      return false;
    }
  }
}

/// Global registry of active page-level [GrassBagWebBackdropController]s so
/// `Overlay` entries (modal sheets, dialogs, context menus, toasts) mounted
/// outside [GrassBagGlassPage] still refract the live page scene behind them.
abstract final class GrassBagWebBackdropRegistry {
  static final List<GrassBagWebBackdropController> _stack =
      <GrassBagWebBackdropController>[];
  static final ChangeNotifier _activeChanged = ChangeNotifier();

  static GrassBagWebBackdropController? get current =>
      _stack.isEmpty ? null : _stack.last;

  static Listenable get activeListenable => _activeChanged;

  static void register(GrassBagWebBackdropController controller) {
    _stack.remove(controller);
    _stack.add(controller);
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    _activeChanged.notifyListeners();
  }

  static void unregister(GrassBagWebBackdropController controller) {
    if (_stack.remove(controller)) {
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      _activeChanged.notifyListeners();
    }
  }
}

/// Singleton preloader & resource holder for `shaders/grassbag_liquid_glass_web.frag`.
///
/// Works deterministically on:
/// - Flutter Web SkWasm WebGL2
/// - Flutter Web CanvasKit WebGL2
/// - Headless Skia `flutter test` VM (both golden tests and widget tests)
class GrassBagWebLiquidGlassEngine {
  static const String shaderAssetPath =
      'shaders/grassbag_liquid_glass_web.frag';

  static ui.FragmentProgram? _program;
  static Future<void>? _loading;
  static bool _failed = false;
  static ui.Image? _dummyImage;
  static final ChangeNotifier _readyNotifier = ChangeNotifier();

  static ui.FragmentProgram? get program => _program;
  static Listenable get readyListenable => _readyNotifier;
  static bool get isLoaded => _program != null;
  static bool get hasFailed => _failed;

  /// Synchronous 1×1 transparent placeholder image bound to sampler slot 0
  /// whenever PATH B runs (frame 0 or isolated widget without a backdrop host),
  /// satisfying CanvasKit's non-null `makeShaderWithChildren` requirement.
  static ui.Image get dummyImage {
    final existing = _dummyImage;
    if (existing != null) return existing;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.drawRect(
      const ui.Rect.fromLTWH(0, 0, 1, 1),
      ui.Paint()..color = const ui.Color(0x00000000),
    );
    final picture = recorder.endRecording();
    try {
      return _dummyImage = picture.toImageSync(1, 1);
    } finally {
      picture.dispose();
    }
  }

  /// Begins asynchronous loading of `shaders/grassbag_liquid_glass_web.frag`.
  static Future<void> warmUp() {
    if (_program != null || _failed) {
      return Future<void>.value();
    }
    return _loading ??= _loadInternal();
  }

  static Future<void> _loadInternal() async {
    try {
      final prog = await ui.FragmentProgram.fromAsset(shaderAssetPath);
      _program = prog;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      _readyNotifier.notifyListeners();
    } catch (_) {
      _failed = true;
    } finally {
      _loading = null;
    }
  }

  /// Test-only helper to inspect or reset failed state between isolated tests.
  @visibleForTesting
  static void resetForTesting({bool clearProgram = false}) {
    _failed = false;
    _loading = null;
    if (clearProgram) {
      _program = null;
    }
  }
}

/// Exact 1:1 Android `KyantLiquidGlassStyle` optical recipes WITHOUT the
/// `|| kIsWeb` frosted nerf in `kyant_liquid_glass.dart`, guaranteeing identical
/// refraction, chromatic dispersion, Regular tone-mapping, and `BlendMode.hue`
/// tinted glass on Flutter Web and non-Impeller `flutter test` hosts.
abstract final class GrassBagWebGlassStyle {
  static double _scaleChromatic(
    double opticalStrength,
    double atDefault,
    double atMax, {
    bool reduceDispersion = false,
  }) {
    final s = opticalStrength.clamp(0.0, 1.0);
    if (s <= 0.001) return 0.0;
    final raw = s <= 0.50
        ? atDefault * (s / 0.50)
        : atDefault + (atMax - atDefault) * ((s - 0.50) / 0.50);
    return reduceDispersion ? math.min(raw, 0.38) : raw;
  }

  static KyantLiquidGlassStyle chrome(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    bool elevated = false,
    bool clear = false,
    Color? tintColor,
    double opticalStrength = 0.50,
    bool reduceDispersion = false,
  }) {
    final isFrosted = tier == GrassBagGlassTier.frosted;
    final s = opticalStrength.clamp(0.0, 1.0);
    final hasTint = tintColor != null && tintColor.a > 0.001;
    if (!clear && !isFrosted && !hasTint) {
      return KyantLiquidGlassStyle(
        regularSamples: reduceDispersion ? 8 : 16,
        diffusion: 0.5,
        blurRadius: elevated ? 2.4 : 1.5,
        refractionHeight: (elevated ? 7.28 : 6.24) + 4.16 * s,
        refractionAmount: (elevated ? 12.96 : 10.80) + 9.72 * s,
        depthEffect: false,
        chromaticAberration:
            reduceDispersion ? 0.0 : math.max(0.0, s - 0.5) * 0.16,
        contrast: 1.0,
        saturation: t.isDark ? 1.02 : 0.82,
        surfaceColor: t.isDark
            ? const Color(0xFF343E52).withValues(alpha: 0.76)
            : const Color(0xFFF8F9FC).withValues(alpha: 0.76),
        highlightAlpha: t.isDark ? 0.091 : 0.12,
        highlightFalloff: 1.18,
        highlightWidth: 0.92,
        highlightBlur: 0.28,
        ambientEdgeDarken: t.isDark ? 0.12 : 0.15,
        specularSheen: t.isDark ? 0.15 : 0.17,
        shadows: [
          BoxShadow(
            color: Colors.black.withValues(
              alpha: t.isDark
                  ? (elevated ? 0.26 : 0.18)
                  : (elevated ? 0.08 : 0.045),
            ),
            blurRadius: elevated ? 18.0 : 12.0,
            offset: Offset(0, elevated ? 4.0 : 2.5),
          ),
        ],
      );
    }
    final surface = hasTint
        ? tintColor
        : (t.isDark
            ? (isFrosted
                ? const Color(0xFF141820)
                    .withValues(alpha: elevated ? 0.52 : 0.42)
                : const Color(0xFF101622)
                    .withValues(alpha: elevated ? 0.30 : 0.18))
            : (isFrosted
                ? const Color(0xFFFAFAFA)
                    .withValues(alpha: elevated ? 0.66 : 0.56)
                : Colors.white.withValues(alpha: elevated ? 0.30 : 0.20)));
    return KyantLiquidGlassStyle(
      blurRadius: isFrosted ? 10.0 : (clear ? 0.0 : (elevated ? 2.4 : 1.5)),
      refractionHeight: isFrosted ? 0.0 : ((elevated ? 14.0 : 12.0) + 8.0 * s),
      refractionAmount: isFrosted ? 0.0 : ((elevated ? 24.0 : 20.0) + 18.0 * s),
      depthEffect: !isFrosted,
      chromaticAberration: isFrosted
          ? 0.0
          : _scaleChromatic(s, 0.20, 0.42, reduceDispersion: reduceDispersion),
      brightness: (!t.isDark && !isFrosted) ? 0.025 : 0.0,
      contrast: isFrosted ? 1.0 : 1.04,
      saturation: isFrosted ? 1.15 : (t.isDark ? 1.58 : 1.70),
      surfaceColor: surface,
      highlightKind: KyantHighlightKind.defaultSpecular,
      highlightAlpha: t.isDark ? 0.70 : 0.92,
      highlightAngleDeg: 45.0,
      highlightFalloff: 1.18,
      highlightWidth: 0.92,
      highlightBlur: 0.28,
      ambientEdgeDarken: t.isDark ? 0.0 : 0.15,
      specularSheen: isFrosted ? 0.22 : (t.isDark ? 0.56 : 0.64),
      shadows: [
        BoxShadow(
          color: Colors.black.withValues(
            alpha: t.isDark
                ? (elevated ? 0.32 : 0.22)
                : (elevated ? 0.10 : 0.065),
          ),
          blurRadius: elevated ? 20.0 : 14.0,
          offset: Offset(0, elevated ? 5.5 : 3.5),
        ),
      ],
    );
  }

  static KyantLiquidGlassStyle button(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    Color? tint,
    Color? surfaceColor,
    bool elevated = false,
    bool insideGlass = false,
    bool regular = false,
    bool clear = false,
    double opticalStrength = 0.50,
    bool reduceDispersion = false,
  }) {
    final isFrosted = tier == GrassBagGlassTier.frosted;
    final s = opticalStrength.clamp(0.0, 1.0);
    final hasTint = tint != null && tint.a > 0.001;
    if (regular &&
        !isFrosted &&
        !insideGlass &&
        !hasTint &&
        surfaceColor == null) {
      return chrome(
        t,
        tier,
        elevated: elevated,
        opticalStrength: s,
        reduceDispersion: reduceDispersion,
      );
    }
    final resolvedSurface = surfaceColor ??
        (hasTint
            ? Colors.transparent
            : (t.isDark
                ? (isFrosted
                    ? const Color(0xFF161C26).withValues(alpha: 0.44)
                    : Colors.white
                        .withValues(alpha: insideGlass ? 0.10 : 0.085))
                : (isFrosted
                    ? const Color(0xFFFAFAFA).withValues(alpha: 0.58)
                    : Colors.white
                        .withValues(alpha: insideGlass ? 0.24 : 0.16))));
    return KyantLiquidGlassStyle(
      blurRadius: isFrosted
          ? (insideGlass ? 0.0 : 8.0)
          : (insideGlass || clear ? 0.0 : 1.15),
      refractionHeight: isFrosted
          ? 0.0
          : (insideGlass ? (9.5 + 3.5 * s) : (11.0 + 7.0 * s)),
      refractionAmount: isFrosted
          ? 0.0
          : (insideGlass ? (16.0 + 8.0 * s) : (20.0 + 16.0 * s)),
      depthEffect: !isFrosted,
      chromaticAberration: (isFrosted || insideGlass)
          ? 0.0
          : _scaleChromatic(s, 0.22, 0.42, reduceDispersion: reduceDispersion),
      brightness:
          (!t.isDark && !isFrosted && !hasTint && !insideGlass) ? 0.025 : 0.0,
      contrast: (isFrosted || insideGlass) ? 1.02 : 1.045,
      saturation: isFrosted
          ? 1.12
          : (insideGlass ? 1.08 : (t.isDark ? 1.58 : 1.70)),
      surfaceColor: resolvedSurface,
      tintColor: hasTint
          ? tint.withValues(alpha: t.isDark ? 0.66 : 0.72)
          : Colors.transparent,
      highlightKind: KyantHighlightKind.defaultSpecular,
      highlightAlpha: hasTint
          ? (t.isDark ? 0.74 : 0.88)
          : (t.isDark ? 0.68 : 0.92),
      highlightAngleDeg: 45.0,
      highlightFalloff: 1.15,
      highlightWidth: 0.92,
      highlightBlur: 0.28,
      ambientEdgeDarken:
          (!t.isDark && !hasTint) ? (insideGlass ? 0.10 : 0.14) : 0.0,
      specularSheen: isFrosted
          ? 0.22
          : (hasTint ? 0.76 : (t.isDark ? 0.60 : 0.72)),
      shadows: [
        BoxShadow(
          color: hasTint
              ? tint.withValues(alpha: t.isDark ? 0.30 : 0.24)
              : Colors.black.withValues(
                  alpha: t.isDark
                      ? (elevated ? 0.26 : 0.16)
                      : (elevated ? 0.09 : 0.06),
                ),
          blurRadius: elevated ? 16.0 : 12.0,
          offset: Offset(0, elevated ? 4.5 : 3.0),
        ),
      ],
    );
  }

  static KyantLiquidGlassStyle sheet(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    bool isDialog = false,
    Color? tintColor,
    double opticalStrength = 0.50,
    bool reduceDispersion = false,
  }) {
    final isFrosted = tier == GrassBagGlassTier.frosted;
    final s = opticalStrength.clamp(0.0, 1.0);
    final hasTint = tintColor != null && tintColor.a > 0.001;
    final neutral = !isFrosted && !hasTint;
    final height = (isDialog ? 18.0 : 16.0) + 8.0 * s;
    final amount = (isDialog ? 32.0 : 28.0) + 18.0 * s;
    final surface = hasTint
        ? tintColor
        : (t.isDark
            ? (isFrosted ? const Color(0xFF131A26) : const Color(0xFF273246))
                .withValues(
                alpha: isFrosted ? 0.58 : (isDialog ? 0.68 : 0.58),
              )
            : Colors.white.withValues(
                alpha: isFrosted ? 0.70 : (isDialog ? 0.72 : 0.62),
              ));
    return KyantLiquidGlassStyle(
      diffusion: neutral ? 0.5 : null,
      blurRadius: isFrosted ? 12.0 : (isDialog ? 5.6 : 4.6),
      refractionHeight: isFrosted ? 0.0 : height * (neutral ? 0.62 : 1.0),
      refractionAmount: isFrosted ? 0.0 : amount * (neutral ? 0.60 : 1.0),
      depthEffect: !isFrosted && !neutral,
      chromaticAberration: isFrosted
          ? 0.0
          : (neutral
              ? (reduceDispersion ? 0.0 : math.max(0.0, s - 0.5) * 0.12)
              : _scaleChromatic(s, 0.16, 0.36,
                  reduceDispersion: reduceDispersion)),
      brightness:
          hasTint && !t.isDark && !isFrosted ? (isDialog ? 0.04 : 0.025) : 0.0,
      contrast: isFrosted ? 1.0 : 1.035,
      saturation:
          isFrosted ? 1.12 : (neutral ? 1.20 : (t.isDark ? 1.56 : 1.65)),
      surfaceColor: surface,
      highlightKind: KyantHighlightKind.defaultSpecular,
      highlightAlpha: neutral ? 0.17 : (t.isDark ? 0.64 : 0.88),
      highlightAngleDeg: 45.0,
      highlightFalloff: 1.15,
      highlightWidth: 0.92,
      highlightBlur: 0.30,
      ambientEdgeDarken: t.isDark ? 0.0 : 0.12,
      specularSheen:
          isFrosted || neutral ? 0.18 : (t.isDark ? 0.46 : 0.52),
      shadows: [
        BoxShadow(
          color: Colors.black.withValues(alpha: t.isDark ? 0.38 : 0.11),
          blurRadius: isDialog ? 26.0 : 22.0,
          offset: Offset(0, isDialog ? 9.0 : 7.0),
        ),
      ],
    );
  }

  static KyantLiquidGlassStyle liftedLens(
    GrassBagTokens t, {
    required double pressProgress,
    double baseRefractionHeight = 9.0,
    double baseRefractionAmount = 16.0,
    double opticalStrength = 0.50,
    bool reduceDispersion = false,
    bool meltWhiteSurface = true,
    KyantHighlightKind highlightKind = KyantHighlightKind.ambient,
  }) {
    return KyantLiquidGlassStyle.liftedLens(
      t,
      pressProgress: pressProgress,
      baseRefractionHeight: baseRefractionHeight,
      baseRefractionAmount: baseRefractionAmount,
      opticalStrength: opticalStrength,
      reduceDispersion: reduceDispersion,
      meltWhiteSurface: meltWhiteSurface,
      highlightKind: highlightKind,
    );
  }

  static KyantLiquidGlassStyle prismShowcase(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    double blurRadius = 0.0,
    double refractionHeight = 20.0,
    double refractionAmount = 36.0,
    double chromaticAberration = 1.0,
    bool depthEffect = true,
    bool reduceDispersion = false,
  }) {
    final isFrosted = tier == GrassBagGlassTier.frosted;
    final resolvedChromatic = reduceDispersion
        ? math.min(chromaticAberration, 0.38)
        : chromaticAberration;
    return KyantLiquidGlassStyle(
      blurRadius: isFrosted ? 8.0 : blurRadius,
      refractionHeight: isFrosted ? 0.0 : refractionHeight,
      refractionAmount: isFrosted ? 0.0 : refractionAmount,
      depthEffect: !isFrosted && depthEffect,
      chromaticAberration: isFrosted ? 0.0 : resolvedChromatic,
      contrast: isFrosted ? 1.0 : 1.045,
      saturation: isFrosted ? 1.15 : 1.74,
      surfaceColor: t.isDark
          ? Colors.white.withValues(alpha: isFrosted ? 0.12 : 0.03)
          : Colors.white.withValues(alpha: isFrosted ? 0.40 : 0.06),
      highlightKind: KyantHighlightKind.defaultSpecular,
      highlightAlpha: t.isDark ? 0.74 : 0.94,
      highlightAngleDeg: 45.0,
      highlightFalloff: 1.12,
      highlightWidth: 0.96,
      highlightBlur: 0.30,
      innerShadowRadius: isFrosted ? 0.0 : 4.0,
      innerShadowAlpha: isFrosted ? 0.0 : 0.52,
      ambientEdgeDarken: t.isDark ? 0.0 : 0.10,
      specularSheen: isFrosted ? 0.20 : 0.88,
      shadows: [
        BoxShadow(
          color: Colors.black.withValues(alpha: t.isDark ? 0.28 : 0.10),
          blurRadius: 18.0,
          offset: const Offset(0, 5.5),
        ),
      ],
    );
  }
}

/// Manages throttled, dirty-driven backdrop snapshots for a
/// [GrassBagWebBackdropScope] with strict GPU texture disposal hygiene.
class GrassBagWebBackdropController extends ChangeNotifier {
  GrassBagWebBackdropController({
    required this.capturePixelRatio,
    this.minIntervalMs = 42,
  });

  double capturePixelRatio;
  final int minIntervalMs;

  static const Duration _selfTimingSuppressionWindow =
      Duration(milliseconds: 250);

  RenderRepaintBoundary? _boundary;
  GrassBagWebBackdropSnapshot? _snapshot;
  final List<GrassBagWebBackdropSnapshot> _deferredDispose =
      <GrassBagWebBackdropSnapshot>[];
  int _generation = 0;
  int _lastCaptureMs = 0;
  bool _captureScheduled = false;
  bool _pendingTrailing = false;
  bool _disposed = false;
  int _suppressTimingCount = 0;
  bool _awaitingSelfRepaintFrame = false;
  int _selfRepaintToken = 0;
  Duration? _suppressStartStamp;
  Timer? _throttleTimer;

  GrassBagWebBackdropSnapshot? get snapshot => _snapshot;

  /// Total number of successful backdrop captures performed by this controller.
  int get captureCount => _generation;

  /// Whether [dispose] has been called on this controller.
  bool get isDisposed => _disposed;

  /// Called by `SchedulerBinding.addTimingsCallback` on Web when any frame
  /// finishes rasterizing. Suppresses BOTH the capture frame (Frame K) and the
  /// glass self-repaint frame triggered by [notifyListeners] (Frame K+1) so
  /// idle pages settle to 0 FPS while live chat streams & hover changes still
  /// refresh the backdrop smoothly.
  void onFrameTimingsObserved([List<FrameTiming>? timings]) {
    if (_disposed) return;
    final observedCount =
        (timings != null && timings.isNotEmpty) ? timings.length : 1;
    final now = SchedulerBinding.instance.currentSystemFrameTimeStamp;
    final windowActive = _suppressStartStamp == null ||
        now < _suppressStartStamp! ||
        (now - _suppressStartStamp!) <= _selfTimingSuppressionWindow;

    if (!windowActive) {
      _suppressTimingCount = 0;
      _awaitingSelfRepaintFrame = false;
      _suppressStartStamp = null;
    }

    if (_suppressTimingCount > 0) {
      if (observedCount <= _suppressTimingCount) {
        _suppressTimingCount -= observedCount;
        if (_suppressTimingCount == 0 && !_awaitingSelfRepaintFrame) {
          _suppressStartStamp = null;
        }
        return;
      }
      // Batch contained more frames than our self-caused budget: consume the
      // budget and treat the extra frame(s) as real scene updates.
      _suppressTimingCount = 0;
      _suppressStartStamp = null;
    }

    if (_awaitingSelfRepaintFrame) {
      return;
    }

    markDirty();
  }

  void attachBoundary(RenderRepaintBoundary? boundary) {
    _boundary = boundary;
  }

  /// Requests a clean offscreen backdrop snapshot after the current frame.
  /// Coalesces bursts during 60fps scrolling and performs zero work when idle.
  void markDirty({bool immediate = false}) {
    if (_disposed) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final elapsed = nowMs - _lastCaptureMs;

    if (!immediate && _snapshot != null && elapsed < minIntervalMs) {
      _pendingTrailing = true;
      _throttleTimer ??= Timer(
        Duration(milliseconds: math.max(16, minIntervalMs - elapsed)),
        () {
          _throttleTimer = null;
          if (!_disposed && _pendingTrailing) {
            _pendingTrailing = false;
            _schedulePostFrameCapture();
          }
        },
      );
      return;
    }

    _pendingTrailing = false;
    _schedulePostFrameCapture();
  }

  void _schedulePostFrameCapture() {
    if (_disposed || _captureScheduled) return;
    _captureScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _captureScheduled = false;
      if (_disposed) return;
      captureNow();
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  /// Captures the backdrop layer synchronously (safe on SkWasm, CanvasKit, and
  /// `flutter test` Skia) with all [_WebGlassExcludeLayer] surfaces omitted.
  bool captureNow() {
    if (_disposed) return false;
    final boundary = _boundary;
    if (boundary == null || !boundary.attached || !boundary.hasSize) {
      return false;
    }
    final size = boundary.size;
    if (size.isEmpty || size.width < 2.0 || size.height < 2.0) {
      return false;
    }
    var needsPaint = false;
    assert(() {
      needsPaint = boundary.debugNeedsPaint;
      return true;
    }());
    if (needsPaint) {
      _schedulePostFrameCapture();
      return false;
    }

    Offset origin;
    try {
      origin = boundary.localToGlobal(Offset.zero);
    } catch (_) {
      return false;
    }

    // Cap backing texture dimensions to keep WebGL2 texture upload & memory
    // lean even on 4K displays while staying razor-sharp on 2x Retina.
    final maxDim = math.max(size.width, size.height);
    final cappedPr = (maxDim * capturePixelRatio > 2048.0)
        ? (2048.0 / maxDim).clamp(0.5, capturePixelRatio)
        : capturePixelRatio;

    ui.Image? captured;
    final prevCapturing = GrassBagWebBackdropCaptureContext._isCapturing;
    GrassBagWebBackdropCaptureContext._isCapturing = true;
    try {
      if (boundary is _RenderWebBackdropHost) {
        captured = boundary.captureBackdropImageSync(pixelRatio: cappedPr);
      } else {
        captured = boundary.toImageSync(pixelRatio: cappedPr);
      }
    } catch (_) {
      captured = null;
    } finally {
      GrassBagWebBackdropCaptureContext._isCapturing = prevCapturing;
    }

    if (captured == null) return false;
    if (_disposed) {
      captured.dispose();
      return false;
    }

    final previous = _snapshot;
    _generation += 1;
    _lastCaptureMs = DateTime.now().millisecondsSinceEpoch;
    _snapshot = GrassBagWebBackdropSnapshot(
      image: captured,
      hostGlobalOrigin: origin,
      hostLogicalSize: size,
      generation: _generation,
    );

    if (previous != null) {
      previous.markDisposed();
      _deferredDispose.add(previous);
    }

    final inActiveFrame =
        SchedulerBinding.instance.schedulerPhase != SchedulerPhase.idle;

    notifyListeners();

    final scheduledSelfRepaint = SchedulerBinding.instance.hasScheduledFrame;
    _suppressTimingCount =
        (inActiveFrame ? 1 : 0) + (scheduledSelfRepaint ? 1 : 0);
    _suppressStartStamp = _suppressTimingCount > 0
        ? SchedulerBinding.instance.currentSystemFrameTimeStamp
        : null;
    if (scheduledSelfRepaint) {
      _awaitingSelfRepaintFrame = true;
      final token = ++_selfRepaintToken;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (!_disposed && _selfRepaintToken == token) {
          _awaitingSelfRepaintFrame = false;
          if (_suppressTimingCount == 0) {
            _suppressStartStamp = null;
          }
        }
      });
    } else {
      _awaitingSelfRepaintFrame = false;
    }

    if (previous != null) {
      _scheduleDeferredSnapshotRelease(
        <GrassBagWebBackdropSnapshot>[previous],
        remainingHops: 1,
        ensureFrameOnNextHop: false,
        onDisposed: () => _deferredDispose.remove(previous),
      );
    }

    return true;
  }

  static void _scheduleDeferredSnapshotRelease(
    List<GrassBagWebBackdropSnapshot> batch, {
    required int remainingHops,
    required bool ensureFrameOnNextHop,
    VoidCallback? onDisposed,
  }) {
    if (batch.isEmpty) return;
    if (remainingHops <= 0) {
      for (final snap in batch) {
        snap.disposeImage();
      }
      onDisposed?.call();
      return;
    }
    final binding = SchedulerBinding.instance;
    binding.addPostFrameCallback((_) {
      if (remainingHops == 1) {
        for (final snap in batch) {
          snap.disposeImage();
        }
        onDisposed?.call();
      } else {
        _scheduleDeferredSnapshotRelease(
          batch,
          remainingHops: remainingHops - 1,
          ensureFrameOnNextHop: ensureFrameOnNextHop,
          onDisposed: onDisposed,
        );
        if (ensureFrameOnNextHop) {
          binding.ensureVisualUpdate();
        }
      }
    });
    if (remainingHops == 1 && ensureFrameOnNextHop) {
      binding.ensureVisualUpdate();
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _throttleTimer?.cancel();
    _throttleTimer = null;
    _boundary = null;
    _suppressTimingCount = 0;
    _awaitingSelfRepaintFrame = false;
    _suppressStartStamp = null;

    final batch = <GrassBagWebBackdropSnapshot>[];
    final current = _snapshot;
    _snapshot = null;
    if (current != null) {
      current.markDisposed();
      batch.add(current);
    }
    if (_deferredDispose.isNotEmpty) {
      for (final snap in _deferredDispose) {
        snap.markDisposed();
        batch.add(snap);
      }
      _deferredDispose.clear();
    }

    // Clear all active listener snapshot references BEFORE calling
    // super.dispose(), and defer GPU ui.Image disposal across the next
    // rasterization cycle (using SchedulerBinding post-frame hops with zero
    // lingering Timers so both production Web overlays and flutter test stay
    // 100% UAF-free and leak-free).
    notifyListeners();
    super.dispose();

    if (batch.isNotEmpty) {
      final phase = SchedulerBinding.instance.schedulerPhase;
      final inActiveFrame =
          phase != SchedulerPhase.idle && phase != SchedulerPhase.postFrameCallbacks;
      _scheduleDeferredSnapshotRelease(
        batch,
        remainingHops: inActiveFrame ? 2 : 1,
        ensureFrameOnNextHop: true,
      );
    }
  }
}

class _WebBackdropInherited extends InheritedWidget {
  const _WebBackdropInherited({
    required this.controller,
    required super.child,
  });

  final GrassBagWebBackdropController controller;

  @override
  bool updateShouldNotify(covariant _WebBackdropInherited oldWidget) =>
      oldWidget.controller != controller;
}

/// Provides a live, self-capture-free backdrop texture for all descendant
/// [GrassBagWebLiquidGlass] surfaces (and overlaid modal routes when
/// [registerGlobally] is true).
class GrassBagWebBackdropScope extends StatefulWidget {
  const GrassBagWebBackdropScope({
    super.key,
    required this.child,
    this.registerGlobally = true,
    this.enabled = true,
  });

  final Widget child;
  final bool registerGlobally;
  final bool enabled;

  /// Test-only override to exercise Web `SchedulerBinding.addTimingsCallback`
  /// registration/unregistration and idle convergence under headless VM tests.
  @visibleForTesting
  static bool? observeFrameTimingsOverrideForTesting;

  static int _activeTimingsObserverCount = 0;

  /// Number of live [GrassBagWebBackdropScope] instances currently registered
  /// with `SchedulerBinding.addTimingsCallback`.
  @visibleForTesting
  static int get debugActiveTimingsObserverCount =>
      _activeTimingsObserverCount;

  static GrassBagWebBackdropController? maybeOf(BuildContext context) {
    final local = context
        .dependOnInheritedWidgetOfExactType<_WebBackdropInherited>()
        ?.controller;
    return local ?? GrassBagWebBackdropRegistry.current;
  }

  @override
  State<GrassBagWebBackdropScope> createState() =>
      _GrassBagWebBackdropScopeState();
}

class _GrassBagWebBackdropScopeState extends State<GrassBagWebBackdropScope>
    with WidgetsBindingObserver {
  late final GrassBagWebBackdropController _controller;
  int _lastThemeSignature = 0;
  bool _timingsRegistered = false;

  bool get _shouldObserveTimings =>
      (GrassBagWebBackdropScope.observeFrameTimingsOverrideForTesting ??
          kIsWeb) &&
      widget.registerGlobally;

  void _syncTimingsCallback() {
    final want = _shouldObserveTimings;
    if (want == _timingsRegistered) return;
    if (want) {
      SchedulerBinding.instance.addTimingsCallback(_onTimings);
      _timingsRegistered = true;
      GrassBagWebBackdropScope._activeTimingsObserverCount += 1;
    } else {
      SchedulerBinding.instance.removeTimingsCallback(_onTimings);
      _timingsRegistered = false;
      GrassBagWebBackdropScope._activeTimingsObserverCount -= 1;
    }
  }

  void _onTimings(List<FrameTiming> timings) {
    if (mounted && widget.enabled) {
      _controller.onFrameTimingsObserved(timings);
    }
  }

  @override
  void initState() {
    super.initState();
    _controller = GrassBagWebBackdropController(
      capturePixelRatio: kIsWeb ? 1.25 : 1.0,
      minIntervalMs: kIsWeb ? 64 : 16,
    );
    WidgetsBinding.instance.addObserver(this);
    _syncTimingsCallback();
    unawaited(GrassBagWebLiquidGlassEngine.warmUp());
    if (widget.registerGlobally && widget.enabled) {
      GrassBagWebBackdropRegistry.register(_controller);
    }
    if (widget.enabled) {
      _controller.markDirty(immediate: true);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final mq = MediaQuery.maybeOf(context);
    final dpr = mq?.devicePixelRatio ?? 1.0;
    _controller.capturePixelRatio =
        kIsWeb ? math.min(dpr, 1.5).clamp(1.0, 1.5) : 1.0;

    final t = GrassBagTokens.of(context);
    final sig = Object.hash(t.isDark, t.accent, t.bgTop, mq?.size);
    if (sig != _lastThemeSignature) {
      _lastThemeSignature = sig;
      if (widget.enabled) {
        _controller.markDirty(immediate: true);
      }
    }
  }

  @override
  void didUpdateWidget(covariant GrassBagWebBackdropScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTimingsCallback();
    if (widget.registerGlobally && widget.enabled) {
      GrassBagWebBackdropRegistry.register(_controller);
    } else if (oldWidget.registerGlobally || !widget.enabled) {
      GrassBagWebBackdropRegistry.unregister(_controller);
    }
    if (widget.enabled && !oldWidget.enabled) {
      _controller.markDirty(immediate: true);
    }
  }

  @override
  void didChangeMetrics() {
    if (widget.enabled) {
      _controller.markDirty();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_timingsRegistered) {
      SchedulerBinding.instance.removeTimingsCallback(_onTimings);
      _timingsRegistered = false;
      GrassBagWebBackdropScope._activeTimingsObserverCount -= 1;
    }
    GrassBagWebBackdropRegistry.unregister(_controller);
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) {
      return widget.child;
    }
    return _WebBackdropInherited(
      controller: _controller,
      child: NotificationListener<ScrollNotification>(
        onNotification: (notification) {
          if (notification is ScrollUpdateNotification ||
              notification is ScrollEndNotification) {
            _controller.markDirty(
              immediate: notification is ScrollEndNotification,
            );
          }
          return false;
        },
        child: _WebBackdropCaptureHost(
          controller: _controller,
          child: widget.child,
        ),
      ),
    );
  }
}

class _WebBackdropCaptureHost extends SingleChildRenderObjectWidget {
  const _WebBackdropCaptureHost({
    required this.controller,
    required super.child,
  });

  final GrassBagWebBackdropController controller;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderWebBackdropHost(controller: controller);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderWebBackdropHost renderObject,
  ) {
    renderObject.controller = controller;
  }
}

class _RenderWebBackdropHost extends RenderRepaintBoundary {
  _RenderWebBackdropHost({required GrassBagWebBackdropController controller})
      : _controller = controller;

  GrassBagWebBackdropController _controller;
  Size? _lastSize;

  set controller(GrassBagWebBackdropController value) {
    if (identical(_controller, value)) return;
    _controller.attachBoundary(null);
    _controller = value;
    if (attached) {
      _controller.attachBoundary(this);
    }
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _controller.attachBoundary(this);
  }

  @override
  void detach() {
    _controller.attachBoundary(null);
    super.detach();
  }

  @override
  void performLayout() {
    super.performLayout();
    if (_lastSize != size) {
      _lastSize = size;
      _controller.markDirty();
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    if (!GrassBagWebBackdropCaptureContext.isCapturing &&
        _controller.snapshot == null) {
      _controller.markDirty(immediate: true);
    }
  }

  /// Captures the subtree rooted at this [RenderRepaintBoundary] into a
  /// [ui.Image] WITHOUT calling [OffsetLayer.buildScene] / [Layer.addToScene]
  /// on the live Flutter layer tree.
  ///
  /// On Flutter Web (both SkWasm and CanvasKit), `ViewRasterizer.draw()` is
  /// async (`await prepareToDraw()` / queued in `RenderQueue`), so the
  /// just-submitted frame's `LayerTree` still references the live
  /// `ContainerLayer._engineLayer` instances when `postFrameCallbacks` executes.
  /// Calling `boundary.toImageSync()` invokes `buildScene()`, rebuilding
  /// ancestor layers and calling `Layer.engineLayer = ...` which synchronously
  /// calls `_engineLayer?.dispose()`. In Flutter Web's `ContainerLayer.dispose()`,
  /// that disposes direct child `PictureLayer`s before the queued frame is
  /// rasterized, causing `MeasureVisitor` / `PaintVisitor` to silently drop
  /// sibling widgets and flicker across the page.
  ///
  /// Walking the public [Layer] tree into a fresh, isolated [ui.SceneBuilder]
  /// with `oldLayer: null` never mutates or disposes any live `engineLayer` or
  /// `_needsAddToScene` flag, and directly skips excluded glass layers.
  ui.Image? captureBackdropImageSync({required double pixelRatio}) {
    final root = layer;
    if (root is! OffsetLayer || !hasSize) return null;
    final bounds = Offset.zero & size;
    final width = (pixelRatio * bounds.width).ceil();
    final height = (pixelRatio * bounds.height).ceil();
    if (width <= 0 || height <= 0) return null;

    final builder = ui.SceneBuilder();
    final ownedEngineLayers = <ui.EngineLayer>[];
    ui.Scene? scene;
    try {
      final transform = Matrix4.diagonal3Values(pixelRatio, pixelRatio, 1.0)
        ..translateByDouble(
          -(bounds.left + root.offset.dx),
          -(bounds.top + root.offset.dy),
          0.0,
          1.0,
        );
      ownedEngineLayers.add(builder.pushTransform(transform.storage));
      _emitLayerIntoIsolatedScene(root, builder, ownedEngineLayers);
      builder.pop();

      scene = builder.build();
      return scene.toImageSync(width, height);
    } finally {
      scene?.dispose();
      // Flutter Web's `ContainerLayer.dispose()` only disposes direct
      // `PictureLayer` children (it does not recurse), so explicitly dispose
      // every temporary `EngineLayer` created above to release cloned pictures.
      for (final engineLayer in ownedEngineLayers) {
        try {
          engineLayer.dispose();
        } catch (_) {}
      }
    }
  }

  static void _emitChildrenIntoIsolatedScene(
    ContainerLayer container,
    ui.SceneBuilder builder,
    List<ui.EngineLayer> owned,
  ) {
    var child = container.firstChild;
    while (child != null) {
      _emitLayerIntoIsolatedScene(child, builder, owned);
      child = child.nextSibling;
    }
  }

  static void _emitLayerIntoIsolatedScene(
    Layer node,
    ui.SceneBuilder builder,
    List<ui.EngineLayer> owned,
  ) {
    if (node is _WebGlassExcludeLayer) {
      if (node.excludeFromBackdrop) return;
      owned.add(builder.pushOffset(node.offset.dx, node.offset.dy));
      _emitChildrenIntoIsolatedScene(node, builder, owned);
      builder.pop();
      return;
    }
    if (node is PictureLayer) {
      final picture = node.picture;
      if (picture == null) return;
      try {
        builder.addPicture(
          Offset.zero,
          picture,
          isComplexHint: node.isComplexHint,
          willChangeHint: node.willChangeHint,
        );
      } catch (_) {}
      return;
    }
    if (node is TransformLayer) {
      final transform = node.transform;
      final offset = node.offset;
      if (transform != null) {
        final effective = offset != Offset.zero
            ? (Matrix4.translationValues(offset.dx, offset.dy, 0.0)
                ..multiply(transform))
            : transform;
        owned.add(builder.pushTransform(effective.storage));
        _emitChildrenIntoIsolatedScene(node, builder, owned);
        builder.pop();
      } else if (offset != Offset.zero) {
        owned.add(builder.pushOffset(offset.dx, offset.dy));
        _emitChildrenIntoIsolatedScene(node, builder, owned);
        builder.pop();
      } else {
        _emitChildrenIntoIsolatedScene(node, builder, owned);
      }
      return;
    }
    if (node is OpacityLayer) {
      final alpha = node.alpha;
      if (alpha != null) {
        owned.add(builder.pushOpacity(alpha, offset: node.offset));
        _emitChildrenIntoIsolatedScene(node, builder, owned);
        builder.pop();
      } else {
        _emitChildrenIntoIsolatedScene(node, builder, owned);
      }
      return;
    }
    if (node is ImageFilterLayer) {
      final filter = node.imageFilter;
      if (filter != null) {
        owned.add(builder.pushImageFilter(filter, offset: node.offset));
        _emitChildrenIntoIsolatedScene(node, builder, owned);
        builder.pop();
      } else {
        _emitChildrenIntoIsolatedScene(node, builder, owned);
      }
      return;
    }
    if (node is OffsetLayer) {
      owned.add(builder.pushOffset(node.offset.dx, node.offset.dy));
      _emitChildrenIntoIsolatedScene(node, builder, owned);
      builder.pop();
      return;
    }
    if (node is ClipRectLayer) {
      final rect = node.clipRect;
      if (rect != null) {
        owned.add(builder.pushClipRect(rect, clipBehavior: node.clipBehavior));
        _emitChildrenIntoIsolatedScene(node, builder, owned);
        builder.pop();
      } else {
        _emitChildrenIntoIsolatedScene(node, builder, owned);
      }
      return;
    }
    if (node is ClipRRectLayer) {
      final rrect = node.clipRRect;
      if (rrect != null) {
        owned.add(
          builder.pushClipRRect(rrect, clipBehavior: node.clipBehavior),
        );
        _emitChildrenIntoIsolatedScene(node, builder, owned);
        builder.pop();
      } else {
        _emitChildrenIntoIsolatedScene(node, builder, owned);
      }
      return;
    }
    if (node is ClipRSuperellipseLayer) {
      final rsuper = node.clipRSuperellipse;
      if (rsuper != null) {
        owned.add(
          builder.pushClipRSuperellipse(
            rsuper,
            clipBehavior: node.clipBehavior,
          ),
        );
        _emitChildrenIntoIsolatedScene(node, builder, owned);
        builder.pop();
      } else {
        _emitChildrenIntoIsolatedScene(node, builder, owned);
      }
      return;
    }
    if (node is ClipPathLayer) {
      final path = node.clipPath;
      if (path != null) {
        owned.add(builder.pushClipPath(path, clipBehavior: node.clipBehavior));
        _emitChildrenIntoIsolatedScene(node, builder, owned);
        builder.pop();
      } else {
        _emitChildrenIntoIsolatedScene(node, builder, owned);
      }
      return;
    }
    if (node is ColorFilterLayer) {
      final filter = node.colorFilter;
      if (filter != null) {
        owned.add(builder.pushColorFilter(filter));
        _emitChildrenIntoIsolatedScene(node, builder, owned);
        builder.pop();
      } else {
        _emitChildrenIntoIsolatedScene(node, builder, owned);
      }
      return;
    }
    if (node is ShaderMaskLayer) {
      final shader = node.shader;
      final maskRect = node.maskRect;
      final blendMode = node.blendMode;
      if (shader != null && maskRect != null && blendMode != null) {
        owned.add(builder.pushShaderMask(shader, maskRect, blendMode));
        _emitChildrenIntoIsolatedScene(node, builder, owned);
        builder.pop();
      } else {
        _emitChildrenIntoIsolatedScene(node, builder, owned);
      }
      return;
    }
    if (node is BackdropFilterLayer) {
      final filter = node.filter;
      if (filter != null) {
        owned.add(
          builder.pushBackdropFilter(filter, blendMode: node.blendMode),
        );
        _emitChildrenIntoIsolatedScene(node, builder, owned);
        builder.pop();
      } else {
        _emitChildrenIntoIsolatedScene(node, builder, owned);
      }
      return;
    }
    if (node is LeaderLayer) {
      owned.add(builder.pushOffset(node.offset.dx, node.offset.dy));
      _emitChildrenIntoIsolatedScene(node, builder, owned);
      builder.pop();
      return;
    }
    if (node is FollowerLayer) {
      if (node.link.leader == null && !(node.showWhenUnlinked ?? false)) {
        return;
      }
      final first = node.firstChild;
      if (first == null) return;
      final mat = Matrix4.identity();
      try {
        if (node.getLastTransform() == null && node.unlinkedOffset == null) {
          return;
        }
        node.applyTransform(first, mat);
      } catch (_) {
        return;
      }
      owned.add(builder.pushTransform(mat.storage));
      _emitChildrenIntoIsolatedScene(node, builder, owned);
      builder.pop();
      return;
    }
    if (node is TextureLayer) {
      builder.addTexture(
        node.textureId,
        offset: node.rect.topLeft,
        width: node.rect.width,
        height: node.rect.height,
        freeze: node.freeze,
        filterQuality: node.filterQuality,
      );
      return;
    }
    if (node is PlatformViewLayer || node is PerformanceOverlayLayer) {
      return;
    }
    if (node is ContainerLayer) {
      _emitChildrenIntoIsolatedScene(node, builder, owned);
    }
  }
}

/// Custom [OffsetLayer] whose [excludeFromBackdrop] flag lets
/// [_RenderWebBackdropHost.captureBackdropImageSync] omit floating glass
/// surfaces from the isolated backdrop scene without invalidating or disposing
/// retained ancestor engine layers during normal compositing.
class _WebGlassExcludeLayer extends OffsetLayer {
  _WebGlassExcludeLayer({this.excludeFromBackdrop = true});

  bool excludeFromBackdrop;

  @override
  void addToScene(ui.SceneBuilder builder) {
    if (excludeFromBackdrop && GrassBagWebBackdropCaptureContext.isCapturing) {
      return;
    }
    super.addToScene(builder);
  }
}

RRect _resolveWebRRect(
  Size size,
  BorderRadius borderRadius, {
  required bool isCapsule,
  required bool isCircle,
}) {
  final rect = Offset.zero & size;
  final maxR = size.shortestSide * 0.5;
  if (isCircle || isCapsule) {
    return RRect.fromRectAndRadius(rect, Radius.circular(maxR));
  }
  return RRect.fromRectAndCorners(
    rect,
    topLeft: Radius.circular(borderRadius.topLeft.x.clamp(0.0, maxR)),
    topRight: Radius.circular(borderRadius.topRight.x.clamp(0.0, maxR)),
    bottomRight: Radius.circular(borderRadius.bottomRight.x.clamp(0.0, maxR)),
    bottomLeft: Radius.circular(borderRadius.bottomLeft.x.clamp(0.0, maxR)),
  );
}

RSuperellipse _resolveWebRSuperellipse(Size size, BorderRadius borderRadius) {
  final rect = Offset.zero & size;
  final maxR = size.shortestSide * 0.5;
  return RSuperellipse.fromRectAndCorners(
    rect,
    topLeft: Radius.circular(borderRadius.topLeft.x.clamp(0.0, maxR)),
    topRight: Radius.circular(borderRadius.topRight.x.clamp(0.0, maxR)),
    bottomRight: Radius.circular(borderRadius.bottomRight.x.clamp(0.0, maxR)),
    bottomLeft: Radius.circular(borderRadius.bottomLeft.x.clamp(0.0, maxR)),
  );
}

/// Core Web & Non-Impeller Android-Parity Liquid Glass surface powered by
/// `shaders/grassbag_liquid_glass_web.frag` + live [GrassBagWebBackdropScope].
class GrassBagWebLiquidGlass extends StatefulWidget {
  const GrassBagWebLiquidGlass({
    super.key,
    required this.child,
    required this.style,
    this.borderRadius = BorderRadius.zero,
    this.isCapsule = false,
    this.isCircle = false,
    this.visibility = 1.0,
    this.pressPos = Offset.zero,
    this.pressIntensity = 0.0,
    this.enabled = true,
    this.clipBehavior = Clip.none,
    this.markAsGlassAncestor = true,
    this.excludeFromBackdrop = true,
  });

  final Widget child;
  final KyantLiquidGlassStyle style;
  final BorderRadius borderRadius;
  final bool isCapsule;
  final bool isCircle;
  final double visibility;
  final Offset pressPos;
  final double pressIntensity;
  final bool enabled;
  final Clip clipBehavior;
  final bool markAsGlassAncestor;
  final bool excludeFromBackdrop;

  @override
  State<GrassBagWebLiquidGlass> createState() => _GrassBagWebLiquidGlassState();
}

class _GrassBagWebLiquidGlassState extends State<GrassBagWebLiquidGlass> {
  final ValueNotifier<GrassBagWebBackdropController?> _backdropCtrlNotifier =
      ValueNotifier<GrassBagWebBackdropController?>(null);
  bool _listeningToEngine = false;

  void _syncEngineSubscription() {
    final want = widget.enabled && GrassBagWebLiquidGlassEngine.program == null;
    if (want && !_listeningToEngine) {
      unawaited(GrassBagWebLiquidGlassEngine.warmUp());
      GrassBagWebLiquidGlassEngine.readyListenable
          .addListener(_onEngineUpdate);
      _listeningToEngine = true;
    } else if (!want && _listeningToEngine) {
      GrassBagWebLiquidGlassEngine.readyListenable
          .removeListener(_onEngineUpdate);
      _listeningToEngine = false;
    }
  }

  GrassBagWebBackdropController? _resolveBackdropControllerWithoutDepend() {
    return context
            .getInheritedWidgetOfExactType<_WebBackdropInherited>()
            ?.controller ??
        GrassBagWebBackdropRegistry.current;
  }

  @override
  void initState() {
    super.initState();
    _syncEngineSubscription();
    GrassBagWebBackdropRegistry.activeListenable
        .addListener(_onRegistryChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _backdropCtrlNotifier.value = GrassBagWebBackdropScope.maybeOf(context);
  }

  @override
  void didUpdateWidget(covariant GrassBagWebLiquidGlass oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.enabled != oldWidget.enabled) {
      _syncEngineSubscription();
      if (widget.enabled) {
        _backdropCtrlNotifier.value = _resolveBackdropControllerWithoutDepend();
      }
    }
  }

  void _onRegistryChanged() {
    if (!mounted || !widget.enabled) return;
    _backdropCtrlNotifier.value = _resolveBackdropControllerWithoutDepend();
  }

  void _onEngineUpdate() {
    if (_listeningToEngine) {
      GrassBagWebLiquidGlassEngine.readyListenable
          .removeListener(_onEngineUpdate);
      _listeningToEngine = false;
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    if (_listeningToEngine) {
      GrassBagWebLiquidGlassEngine.readyListenable
          .removeListener(_onEngineUpdate);
      _listeningToEngine = false;
    }
    GrassBagWebBackdropRegistry.activeListenable
        .removeListener(_onRegistryChanged);
    _backdropCtrlNotifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) {
      return widget.child;
    }

    final t = GrassBagTokens.of(context);
    final style = widget.style.tuned(AndroidGlassTuningScope.of(context));
    final program = GrassBagWebLiquidGlassEngine.program;
    final Widget scopedChild = widget.markAsGlassAncestor
        ? KyantGlassAncestorScope(child: widget.child)
        : widget.child;

    return _WebLiquidGlassShaderBox(
      program: program,
      controllerListenable: _backdropCtrlNotifier,
      style: style,
      borderRadius: widget.borderRadius,
      isCapsule: widget.isCapsule,
      isCircle: widget.isCircle,
      isDark: t.isDark,
      visibility: widget.visibility,
      pressPos: widget.pressPos,
      pressIntensity: widget.pressIntensity,
      clipBehavior: widget.clipBehavior,
      excludeFromBackdrop: widget.excludeFromBackdrop,
      child: scopedChild,
    );
  }
}

class _WebLiquidGlassShaderBox extends SingleChildRenderObjectWidget {
  const _WebLiquidGlassShaderBox({
    required this.program,
    required this.controllerListenable,
    required this.style,
    required this.borderRadius,
    required this.isCapsule,
    required this.isCircle,
    required this.isDark,
    required this.visibility,
    required this.pressPos,
    required this.pressIntensity,
    required this.clipBehavior,
    required this.excludeFromBackdrop,
    required super.child,
  });

  final ui.FragmentProgram? program;
  final ValueListenable<GrassBagWebBackdropController?> controllerListenable;
  final KyantLiquidGlassStyle style;
  final BorderRadius borderRadius;
  final bool isCapsule;
  final bool isCircle;
  final bool isDark;
  final double visibility;
  final Offset pressPos;
  final double pressIntensity;
  final Clip clipBehavior;
  final bool excludeFromBackdrop;

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderWebLiquidGlass(
      program: program,
      controllerListenable: controllerListenable,
      style: style,
      borderRadius: borderRadius,
      isCapsule: isCapsule,
      isCircle: isCircle,
      isDark: isDark,
      visibility: visibility,
      pressPos: pressPos,
      pressIntensity: pressIntensity,
      clipBehavior: clipBehavior,
      excludeFromBackdrop: excludeFromBackdrop,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderWebLiquidGlass renderObject,
  ) {
    renderObject
      ..program = program
      ..controllerListenable = controllerListenable
      ..style = style
      ..borderRadius = borderRadius
      ..isCapsule = isCapsule
      ..isCircle = isCircle
      ..isDark = isDark
      ..visibility = visibility
      ..pressPos = pressPos
      ..pressIntensity = pressIntensity
      ..clipBehavior = clipBehavior
      ..excludeFromBackdrop = excludeFromBackdrop;
  }
}

class _RenderWebLiquidGlass extends RenderProxyBox {
  _RenderWebLiquidGlass({
    required ui.FragmentProgram? program,
    required ValueListenable<GrassBagWebBackdropController?>
        controllerListenable,
    required KyantLiquidGlassStyle style,
    required BorderRadius borderRadius,
    required bool isCapsule,
    required bool isCircle,
    required bool isDark,
    required double visibility,
    required Offset pressPos,
    required double pressIntensity,
    required Clip clipBehavior,
    required bool excludeFromBackdrop,
  })  : _program = program,
        _shader = program?.fragmentShader(),
        _controllerListenable = controllerListenable,
        _controller = controllerListenable.value,
        _snapshot = controllerListenable.value?.snapshot,
        _style = style,
        _borderRadius = borderRadius,
        _isCapsule = isCapsule,
        _isCircle = isCircle,
        _isDark = isDark,
        _visibility = visibility.clamp(0.0, 1.0),
        _pressPos = pressPos,
        _pressIntensity = pressIntensity.clamp(0.0, 1.0),
        _clipBehavior = clipBehavior,
        _excludeFromBackdrop = excludeFromBackdrop;

  ui.FragmentProgram? _program;
  ui.FragmentShader? _shader;
  set program(ui.FragmentProgram? value) {
    if (identical(_program, value)) return;
    _program = value;
    _shader?.dispose();
    _shader = value?.fragmentShader();
    markNeedsPaint();
  }

  ValueListenable<GrassBagWebBackdropController?> _controllerListenable;
  GrassBagWebBackdropController? _controller;
  GrassBagWebBackdropSnapshot? _snapshot;

  set controllerListenable(
    ValueListenable<GrassBagWebBackdropController?> value,
  ) {
    if (identical(_controllerListenable, value)) return;
    if (attached) {
      _controllerListenable.removeListener(_handleControllerLinkChanged);
    }
    _controllerListenable = value;
    if (attached) {
      _controllerListenable.addListener(_handleControllerLinkChanged);
    }
    _handleControllerLinkChanged();
  }

  void _handleControllerLinkChanged() {
    final nextCtrl = _controllerListenable.value;
    if (!identical(_controller, nextCtrl)) {
      if (attached) {
        _controller?.removeListener(_handleBackdropChanged);
      }
      _controller = nextCtrl;
      if (attached && nextCtrl != null && !nextCtrl.isDisposed) {
        nextCtrl.addListener(_handleBackdropChanged);
      }
    }
    _handleBackdropChanged();
  }

  void _handleBackdropChanged() {
    final next = _controller?.snapshot;
    if (identical(_snapshot, next)) return;
    _snapshot = next;
    if (attached) {
      markNeedsPaint();
    }
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _controllerListenable.addListener(_handleControllerLinkChanged);
    _controller = _controllerListenable.value;
    final ctrl = _controller;
    if (ctrl != null && !ctrl.isDisposed) {
      ctrl.addListener(_handleBackdropChanged);
    }
    final next = ctrl?.snapshot;
    if (!identical(_snapshot, next)) {
      _snapshot = next;
      markNeedsPaint();
    }
  }

  @override
  void detach() {
    _controllerListenable.removeListener(_handleControllerLinkChanged);
    _controller?.removeListener(_handleBackdropChanged);
    super.detach();
  }

  KyantLiquidGlassStyle _style;
  set style(KyantLiquidGlassStyle value) {
    if (_style == value) return;
    _style = value;
    _cachedPathBFilter = null;
    markNeedsPaint();
  }

  BorderRadius _borderRadius;
  set borderRadius(BorderRadius value) {
    if (_borderRadius == value) return;
    _borderRadius = value;
    markNeedsPaint();
  }

  bool _isCapsule;
  set isCapsule(bool value) {
    if (_isCapsule == value) return;
    _isCapsule = value;
    markNeedsPaint();
  }

  bool _isCircle;
  set isCircle(bool value) {
    if (_isCircle == value) return;
    _isCircle = value;
    markNeedsPaint();
  }

  bool _isDark;
  set isDark(bool value) {
    if (_isDark == value) return;
    _isDark = value;
    markNeedsPaint();
  }

  double _visibility;
  set visibility(double value) {
    final next = value.clamp(0.0, 1.0);
    if ((_visibility - next).abs() < 0.0005) return;
    _visibility = next;
    markNeedsPaint();
  }

  Offset _pressPos;
  set pressPos(Offset value) {
    if (_pressPos == value) return;
    _pressPos = value;
    markNeedsPaint();
  }

  double _pressIntensity;
  set pressIntensity(double value) {
    final next = value.clamp(0.0, 1.0);
    if ((_pressIntensity - next).abs() < 0.0005) return;
    _pressIntensity = next;
    markNeedsPaint();
  }

  Clip _clipBehavior;
  set clipBehavior(Clip value) {
    if (_clipBehavior == value) return;
    _clipBehavior = value;
    markNeedsPaint();
  }

  bool _excludeFromBackdrop;
  set excludeFromBackdrop(bool value) {
    if (_excludeFromBackdrop == value) return;
    _excludeFromBackdrop = value;
    final layer = _excludeLayerHandle.layer;
    if (layer != null) {
      layer.excludeFromBackdrop = value;
    }
    markNeedsPaint();
  }

  final LayerHandle<_WebGlassExcludeLayer> _excludeLayerHandle =
      LayerHandle<_WebGlassExcludeLayer>();
  final LayerHandle<ClipRRectLayer> _pathBClipHandle =
      LayerHandle<ClipRRectLayer>();
  final LayerHandle<ClipRSuperellipseLayer> _pathBSuperClipHandle =
      LayerHandle<ClipRSuperellipseLayer>();
  final LayerHandle<BackdropFilterLayer> _pathBBackdropHandle =
      LayerHandle<BackdropFilterLayer>();
  final LayerHandle<ClipRRectLayer> _childClipHandle =
      LayerHandle<ClipRRectLayer>();
  final LayerHandle<ClipRSuperellipseLayer> _childSuperClipHandle =
      LayerHandle<ClipRSuperellipseLayer>();

  ui.ImageFilter? _cachedPathBFilter;
  Path? _cachedShadowClipPath;
  Object? _cachedShadowGeomKey;
  double _cachedShadowMaxExtent = -1.0;

  @override
  bool get alwaysNeedsCompositing => true;

  @override
  void dispose() {
    _controllerListenable.removeListener(_handleControllerLinkChanged);
    _controller?.removeListener(_handleBackdropChanged);
    _controller = null;
    _snapshot = null;
    _excludeLayerHandle.layer = null;
    _pathBClipHandle.layer = null;
    _pathBSuperClipHandle.layer = null;
    _pathBBackdropHandle.layer = null;
    _childClipHandle.layer = null;
    _childSuperClipHandle.layer = null;
    _cachedPathBFilter = null;
    _shader?.dispose();
    _shader = null;
    super.dispose();
  }

  ui.ImageFilter _buildPathBFilter() {
    final cached = _cachedPathBFilter;
    if (cached != null) return cached;
    final sigma = (_style.blurRadius > 0.1
            ? _style.blurRadius
            : (_style.regularSamples > 0 ? 5.5 : 3.0))
        .clamp(1.0, 14.0);
    final sat = _style.saturation.clamp(0.8, 1.75);
    const rw = 0.2126;
    const gw = 0.7152;
    const bw = 0.0722;
    final satFilter = ui.ColorFilter.matrix(<double>[
      rw + (1 - rw) * sat,
      gw - gw * sat,
      bw - bw * sat,
      0,
      0,
      rw - rw * sat,
      gw + (1 - gw) * sat,
      bw - bw * sat,
      0,
      0,
      rw - rw * sat,
      gw - gw * sat,
      bw + (1 - bw) * sat,
      0,
      0,
      0,
      0,
      0,
      1,
      0,
    ]);
    return _cachedPathBFilter = ui.ImageFilter.compose(
      outer: satFilter,
      inner: ui.ImageFilter.blur(
        sigmaX: sigma,
        sigmaY: sigma,
        tileMode: TileMode.mirror,
      ),
    );
  }

  void _paintOuterShadows(
    Canvas canvas,
    Offset offset, {
    required bool useCircular,
    required RRect rrect,
    required RSuperellipse? superellipse,
  }) {
    if (_style.shadows.isEmpty || _visibility <= 0.01) return;
    var maxExtent = 16.0;
    for (final s in _style.shadows) {
      final ext = s.blurRadius * 2.5 +
          s.spreadRadius.abs() +
          math.max(s.offset.dx.abs(), s.offset.dy.abs()) +
          12.0;
      if (ext > maxExtent) maxExtent = ext;
    }
    final Object geomKey = useCircular ? rrect : superellipse!;
    if (_cachedShadowClipPath == null ||
        _cachedShadowGeomKey != geomKey ||
        (_cachedShadowMaxExtent - maxExtent).abs() > 0.1) {
      _cachedShadowGeomKey = geomKey;
      _cachedShadowMaxExtent = maxExtent;
      final p = Path()
        ..fillType = PathFillType.evenOdd
        ..addRect(rrect.outerRect.inflate(maxExtent));
      if (useCircular) {
        p.addRRect(rrect);
      } else {
        p.addRSuperellipse(superellipse!);
      }
      _cachedShadowClipPath = p;
    }

    canvas.save();
    if (offset != Offset.zero) {
      canvas.translate(offset.dx, offset.dy);
    }
    canvas.clipPath(_cachedShadowClipPath!);
    for (final s in _style.shadows) {
      final paint = Paint()
        ..color = s.color.withValues(alpha: s.color.a * _visibility)
        ..maskFilter = MaskFilter.blur(BlurStyle.normal, s.blurSigma);
      if (useCircular) {
        final shadowRRect = s.spreadRadius == 0.0
            ? rrect.shift(s.offset)
            : rrect.inflate(s.spreadRadius).shift(s.offset);
        canvas.drawRRect(shadowRRect, paint);
      } else {
        final shadowSuper = s.spreadRadius == 0.0
            ? superellipse!.shift(s.offset)
            : superellipse!.inflate(s.spreadRadius).shift(s.offset);
        canvas.drawRSuperellipse(shadowSuper, paint);
      }
    }
    canvas.restore();
  }

  void _paintShaderRect(
    Canvas canvas,
    Offset offset,
    GrassBagWebBackdropSnapshot? validSnapshot,
  ) {
    final shader = _shader;
    if (shader == null) return;

    final matrix = canvas.getTransform();
    final scaleX = math.sqrt(matrix[0] * matrix[0] + matrix[1] * matrix[1]);
    final scaleY = math.sqrt(matrix[4] * matrix[4] + matrix[5] * matrix[5]);
    final originX = matrix[12] + offset.dx * matrix[0] + offset.dy * matrix[4];
    final originY = matrix[13] + offset.dx * matrix[1] + offset.dy * matrix[5];

    final maxR = size.shortestSide * 0.5;
    final double rTL;
    final double rTR;
    final double rBR;
    final double rBL;
    if (_isCircle || _isCapsule) {
      rTL = maxR;
      rTR = maxR;
      rBR = maxR;
      rBL = maxR;
    } else {
      rTL = _borderRadius.topLeft.x.clamp(0.0, maxR);
      rTR = _borderRadius.topRight.x.clamp(0.0, maxR);
      rBR = _borderRadius.bottomRight.x.clamp(0.0, maxR);
      rBL = _borderRadius.bottomLeft.x.clamp(0.0, maxR);
    }

    var bgOffset = Offset.zero;
    var bgLogicalSize = Size.zero;
    var texelStepX = 1.0;
    var texelStepY = 1.0;
    final dummy = GrassBagWebLiquidGlassEngine.dummyImage;
    ui.Image samplerImage = dummy;

    if (validSnapshot != null && validSnapshot.isValid) {
      try {
        final img = validSnapshot.image;
        final imgW = img.width;
        final imgH = img.height;
        if (validSnapshot.isValid && imgW > 1 && imgH > 1) {
          final widgetGlobal = localToGlobal(Offset.zero);
          bgOffset = widgetGlobal - validSnapshot.hostGlobalOrigin;
          bgLogicalSize = validSnapshot.hostLogicalSize;
          texelStepX = 1.0 / imgW.toDouble();
          texelStepY = 1.0 / imgH.toDouble();
          samplerImage = img;
        }
      } catch (_) {
        bgOffset = Offset.zero;
        bgLogicalSize = Size.zero;
        texelStepX = 1.0;
        texelStepY = 1.0;
        samplerImage = dummy;
      }
    }

    final s = _style;
    final angleRad = s.highlightAngleDeg * (math.pi / 180.0);

    // 0..3: uBoxOriginScale
    shader.setFloat(0, originX);
    shader.setFloat(1, originY);
    shader.setFloat(2, scaleX > 0.001 ? scaleX : 1.0);
    shader.setFloat(3, scaleY > 0.001 ? scaleY : 1.0);
    // 4..5: uBoxSize
    shader.setFloat(4, math.max(1.0, size.width));
    shader.setFloat(5, math.max(1.0, size.height));
    // 6..9: uCornerRadii
    shader.setFloat(6, rTL);
    shader.setFloat(7, rTR);
    shader.setFloat(8, rBR);
    shader.setFloat(9, rBL);
    // 10..13: uBackdropMap
    shader.setFloat(10, bgOffset.dx);
    shader.setFloat(11, bgOffset.dy);
    shader.setFloat(12, bgLogicalSize.width);
    shader.setFloat(13, bgLogicalSize.height);
    // 14..15: uTexelStep
    shader.setFloat(14, texelStepX);
    shader.setFloat(15, texelStepY);
    // 16..19: uLensParams
    shader.setFloat(16, s.refractionHeight * _visibility);
    shader.setFloat(17, s.refractionAmount * _visibility);
    shader.setFloat(18, s.depthEffect ? 1.0 : 0.0);
    shader.setFloat(19, s.chromaticAberration * _visibility);
    // 20..23: uColorControls
    shader.setFloat(20, s.brightness);
    shader.setFloat(21, s.contrast);
    shader.setFloat(22, s.saturation);
    shader.setFloat(23, _visibility);
    // 24..27: uSurfaceColor
    shader.setFloat(24, s.surfaceColor.r);
    shader.setFloat(25, s.surfaceColor.g);
    shader.setFloat(26, s.surfaceColor.b);
    shader.setFloat(27, s.surfaceColor.a);
    // 28..31: uTintColor
    shader.setFloat(28, s.tintColor.r);
    shader.setFloat(29, s.tintColor.g);
    shader.setFloat(30, s.tintColor.b);
    shader.setFloat(31, s.tintColor.a);
    // 32..35: uHighlightParams
    shader.setFloat(32, s.highlightKind.shaderValue);
    shader.setFloat(33, s.highlightAlpha);
    shader.setFloat(34, angleRad);
    shader.setFloat(35, s.highlightFalloff);
    // 36..39: uEdgeParams
    shader.setFloat(36, s.highlightWidth);
    shader.setFloat(37, s.highlightBlur);
    shader.setFloat(38, s.innerShadowRadius);
    shader.setFloat(39, s.innerShadowAlpha);
    // 40..43: uInteractiveParams
    shader.setFloat(40, _pressPos.dx);
    shader.setFloat(41, _pressPos.dy);
    shader.setFloat(42, _pressIntensity);
    shader.setFloat(43, s.blurRadius * _visibility);
    // 44..47: uExtraParams
    shader.setFloat(44, s.ambientEdgeDarken);
    shader.setFloat(45, _isDark ? 1.0 : 0.0);
    shader.setFloat(46, s.diffusion ?? 0.5);
    shader.setFloat(47, s.specularSheen);
    // 48..49: uRegularParams
    shader.setFloat(48, s.regularFieldRadius(size.shortestSide * 0.5));
    shader.setFloat(49, s.regularBodyReads.toDouble());

    final bindLiveBackdrop = !identical(samplerImage, dummy) &&
        validSnapshot != null &&
        validSnapshot.isValid;
    if (!bindLiveBackdrop && !identical(samplerImage, dummy)) {
      samplerImage = dummy;
      shader.setFloat(10, 0.0);
      shader.setFloat(11, 0.0);
      shader.setFloat(12, 0.0);
      shader.setFloat(13, 0.0);
      shader.setFloat(14, 1.0);
      shader.setFloat(15, 1.0);
    }

    try {
      shader.setImageSampler(
        0,
        samplerImage,
        filterQuality: ui.FilterQuality.low,
      );
    } catch (_) {
      if (!identical(samplerImage, dummy)) {
        shader.setFloat(10, 0.0);
        shader.setFloat(11, 0.0);
        shader.setFloat(12, 0.0);
        shader.setFloat(13, 0.0);
        shader.setFloat(14, 1.0);
        shader.setFloat(15, 1.0);
        shader.setImageSampler(
          0,
          dummy,
          filterQuality: ui.FilterQuality.low,
        );
      } else {
        rethrow;
      }
    }

    canvas.drawRect(offset & size, Paint()..shader = shader);
  }

  void _paintFallbackBody(
    Canvas canvas,
    Offset offset, {
    required bool useCircular,
    required RRect rrect,
    required RSuperellipse? superellipse,
  }) {
    final hasTint = _style.tintColor.a > 0.001;
    final fill = hasTint
        ? _style.tintColor
            .withValues(alpha: (_style.tintColor.a * _visibility).clamp(0.0, 1.0))
        : (_style.surfaceColor.a > 0.001
            ? _style.surfaceColor.withValues(
                alpha: (_style.surfaceColor.a * _visibility).clamp(0.0, 1.0),
              )
            : (_isDark
                ? const Color(0xFF283244).withValues(alpha: 0.48 * _visibility)
                : Colors.white.withValues(alpha: 0.64 * _visibility)));
    final paint = Paint()..color = fill;
    if (useCircular) {
      canvas.drawRRect(rrect.shift(offset), paint);
    } else {
      canvas.drawRSuperellipse(superellipse!.shift(offset), paint);
    }
  }

  void _paintChild(
    PaintingContext context,
    Offset offset, {
    required bool useCircular,
    required RRect rrect,
    required RSuperellipse? superellipse,
  }) {
    if (_clipBehavior != Clip.none) {
      if (useCircular) {
        _childSuperClipHandle.layer = null;
        _childClipHandle.layer = context.pushClipRRect(
          needsCompositing,
          offset,
          Offset.zero & size,
          rrect,
          super.paint,
          clipBehavior: _clipBehavior,
          oldLayer: _childClipHandle.layer,
        );
      } else {
        _childClipHandle.layer = null;
        _childSuperClipHandle.layer = context.pushClipRSuperellipse(
          needsCompositing,
          offset,
          Offset.zero & size,
          superellipse!,
          super.paint,
          clipBehavior: _clipBehavior,
          oldLayer: _childSuperClipHandle.layer,
        );
      }
    } else {
      _childClipHandle.layer = null;
      _childSuperClipHandle.layer = null;
      super.paint(context, offset);
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (!attached || size.isEmpty || _visibility <= 0.001) {
      super.paint(context, offset);
      return;
    }

    final excludeLayer = (_excludeLayerHandle.layer ??=
        _WebGlassExcludeLayer(excludeFromBackdrop: _excludeFromBackdrop))
      ..excludeFromBackdrop = _excludeFromBackdrop;

    context.pushLayer(
      excludeLayer,
      (ctx, off) => _paintGlassInsideLayer(ctx, off),
      offset,
    );
  }

  void _paintGlassInsideLayer(PaintingContext context, Offset offset) {
    final useCircular = _isCircle || _isCapsule;
    final rrect = _resolveWebRRect(
      size,
      _borderRadius,
      isCapsule: _isCapsule,
      isCircle: _isCircle,
    );
    final superellipse =
        useCircular ? null : _resolveWebRSuperellipse(size, _borderRadius);

    // 1. Inverse-clipped outer elevation shadow (exact 0.00px match to glass shape)
    _paintOuterShadows(
      context.canvas,
      offset,
      useCircular: useCircular,
      rrect: rrect,
      superellipse: superellipse,
    );

    final validSnapshot =
        (_snapshot != null && _snapshot!.isValid) ? _snapshot : null;

    // 2. Optical Liquid Glass pass
    if (_shader != null && validSnapshot != null) {
      // PATH A: Full Android-parity real backdrop refraction + dispersion shader!
      _pathBClipHandle.layer = null;
      _pathBSuperClipHandle.layer = null;
      _pathBBackdropHandle.layer = null;
      _paintShaderRect(context.canvas, offset, validSnapshot);
    } else {
      // PATH B: Seamless Frame-0 / isolated live BackdropFilter + GPU optical shader
      final filter = _buildPathBFilter();
      final bdLayer = (_pathBBackdropHandle.layer ??= BackdropFilterLayer())
        ..filter = filter;

      void pushPathB(PaintingContext ctx, Offset off) {
        ctx.pushLayer(bdLayer, (c, o) {
          if (_shader != null) {
            _paintShaderRect(c.canvas, o, null);
          } else {
            _paintFallbackBody(
              c.canvas,
              o,
              useCircular: useCircular,
              rrect: rrect,
              superellipse: superellipse,
            );
          }
        }, off);
      }

      if (useCircular) {
        _pathBSuperClipHandle.layer = null;
        _pathBClipHandle.layer = context.pushClipRRect(
          needsCompositing,
          offset,
          Offset.zero & size,
          rrect,
          pushPathB,
          clipBehavior: Clip.antiAlias,
          oldLayer: _pathBClipHandle.layer,
        );
      } else {
        _pathBClipHandle.layer = null;
        _pathBSuperClipHandle.layer = context.pushClipRSuperellipse(
          needsCompositing,
          offset,
          Offset.zero & size,
          superellipse!,
          pushPathB,
          clipBehavior: Clip.antiAlias,
          oldLayer: _pathBSuperClipHandle.layer,
        );
      }
    }

    // 3. Paint foreground content sharply on top of the finished Liquid Glass surface
    _paintChild(
      context,
      offset,
      useCircular: useCircular,
      rrect: rrect,
      superellipse: superellipse,
    );
  }
}

/// Web / Non-Impeller counterpart to `KyantInteractiveGlassSurface`.
class GrassBagWebInteractiveGlassSurface extends StatefulWidget {
  const GrassBagWebInteractiveGlassSurface({
    super.key,
    required this.child,
    required this.style,
    this.borderRadius = BorderRadius.zero,
    this.isCapsule = false,
    this.isCircle = false,
    this.interactiveGlow = false,
    this.width,
    this.height,
    this.padding,
    this.alignment,
    this.visibility = 1.0,
    this.materializeAnimation,
    this.foregroundBuilder,
    this.clipBehavior = Clip.none,
  });

  final Widget child;
  final KyantLiquidGlassStyle style;
  final BorderRadius borderRadius;
  final bool isCapsule;
  final bool isCircle;
  final bool interactiveGlow;
  final double? width;
  final double? height;
  final EdgeInsetsGeometry? padding;
  final AlignmentGeometry? alignment;
  final double visibility;
  final Animation<double>? materializeAnimation;
  final Widget Function(double visibility, Widget child)? foregroundBuilder;
  final Clip clipBehavior;

  @override
  State<GrassBagWebInteractiveGlassSurface> createState() =>
      _GrassBagWebInteractiveGlassSurfaceState();
}

class _GrassBagWebInteractiveGlassSurfaceState
    extends State<GrassBagWebInteractiveGlassSurface>
    with SingleTickerProviderStateMixin {
  static final SpringDescription _spring = SpringDescription.withDampingRatio(
    mass: 1.0,
    stiffness: 300.0,
    ratio: 0.60,
  );

  AnimationController? _pressCtrl;
  final ValueNotifier<Offset> _touchPos = ValueNotifier<Offset>(Offset.zero);
  final ChangeNotifier _bus = ChangeNotifier();
  late Listenable _merged;

  void _rebuildMerged() {
    final matAnim = widget.materializeAnimation;
    _merged = matAnim != null
        ? Listenable.merge(<Listenable>[_bus, _touchPos, matAnim])
        : Listenable.merge(<Listenable>[_bus, _touchPos]);
  }

  void _notifyBus() {
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    _bus.notifyListeners();
  }

  @override
  void initState() {
    super.initState();
    _rebuildMerged();
  }

  void _ensurePressCtrl() {
    if (_pressCtrl != null) return;
    _pressCtrl = AnimationController.unbounded(vsync: this, value: 0.0)
      ..addListener(_notifyBus);
  }

  void _animatePress(double target) {
    if (!mounted) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _pressCtrl?.value = 0.0;
      return;
    }
    _ensurePressCtrl();
    _pressCtrl!.animateWith(
      SpringSimulation(
        _spring,
        _pressCtrl!.value,
        target,
        _pressCtrl!.velocity,
        tolerance: const Tolerance(distance: 0.002, velocity: 0.01),
      ),
    );
  }

  @override
  void didUpdateWidget(covariant GrassBagWebInteractiveGlassSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.materializeAnimation != widget.materializeAnimation) {
      _rebuildMerged();
    }
    if (oldWidget.interactiveGlow && !widget.interactiveGlow) {
      _pressCtrl?.stop();
      _pressCtrl?.value = 0.0;
    }
  }

  @override
  void dispose() {
    _pressCtrl?.removeListener(_notifyBus);
    _pressCtrl?.dispose();
    _touchPos.dispose();
    _bus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final Widget inner = (widget.padding != null ||
            widget.alignment != null ||
            widget.width != null ||
            widget.height != null)
        ? Container(
            width: widget.width,
            height: widget.height,
            padding: widget.padding,
            alignment: widget.alignment,
            child: widget.child,
          )
        : widget.child;

    final surface = ListenableBuilder(
      listenable: _merged,
      child: inner,
      builder: (context, child) {
        final vis = (widget.materializeAnimation?.value ?? widget.visibility)
            .clamp(0.0, 1.0);
        final press = (_pressCtrl?.value ?? 0.0).clamp(0.0, 1.0);
        final fg = widget.foregroundBuilder != null
            ? widget.foregroundBuilder!(vis, child!)
            : child!;
        return GrassBagWebLiquidGlass(
          style: widget.style,
          borderRadius: widget.borderRadius,
          isCapsule: widget.isCapsule,
          isCircle: widget.isCircle,
          visibility: vis,
          pressPos: _touchPos.value,
          pressIntensity: widget.interactiveGlow ? press : 0.0,
          clipBehavior: widget.clipBehavior,
          child: fg,
        );
      },
    );

    if (!widget.interactiveGlow) return surface;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) {
        _touchPos.value = e.localPosition;
        _animatePress(1.0);
      },
      onPointerMove: (e) {
        _touchPos.value = e.localPosition;
      },
      onPointerUp: (_) => _animatePress(0.0),
      onPointerCancel: (_) => _animatePress(0.0),
      child: surface,
    );
  }
}

/// Web / Non-Impeller counterpart to `KyantInteractiveGlassButton` with exact
/// Android spring press, magnetic drag stretch, touch spotlight, and shader.
class GrassBagWebInteractiveGlassButton extends StatefulWidget {
  const GrassBagWebInteractiveGlassButton({
    super.key,
    required this.child,
    required this.style,
    required this.onTap,
    this.enabled = true,
    this.isCapsule = true,
    this.isCircle = false,
    this.borderRadius = BorderRadius.zero,
    this.width,
    this.height,
    this.padding,
    this.alignment = Alignment.center,
    this.haptic = true,
    this.clipBehavior = Clip.none,
    this.visibility = 1.0,
    this.materializeAnimation,
    this.suppressStretch = false,
  });

  final Widget child;
  final KyantLiquidGlassStyle style;
  final VoidCallback? onTap;
  final bool enabled;
  final bool isCapsule;
  final bool isCircle;
  final BorderRadius borderRadius;
  final double? width;
  final double? height;
  final EdgeInsetsGeometry? padding;
  final AlignmentGeometry alignment;
  final bool haptic;
  final Clip clipBehavior;
  final double visibility;
  final Animation<double>? materializeAnimation;
  final bool suppressStretch;

  @override
  State<GrassBagWebInteractiveGlassButton> createState() =>
      _GrassBagWebInteractiveGlassButtonState();
}

class _GrassBagWebInteractiveGlassButtonState
    extends State<GrassBagWebInteractiveGlassButton>
    with TickerProviderStateMixin {
  static final SpringDescription _kyantSpring =
      SpringDescription.withDampingRatio(
    mass: 1.0,
    stiffness: 300.0,
    ratio: 0.58,
  );

  AnimationController? _pressCtrl;
  AnimationController? _offsetXCtrl;
  AnimationController? _offsetYCtrl;
  final ValueNotifier<Offset> _touchPos = ValueNotifier<Offset>(Offset.zero);
  final ChangeNotifier _bus = ChangeNotifier();
  late Listenable _merged;

  int? _activePointer;
  Offset _startPos = Offset.zero;
  bool _inScrollable = false;
  bool _engaged = false;
  bool _didEngage = false;

  static double _tanh(double x) {
    final e2x = math.exp(2.0 * x.clamp(-6.0, 6.0));
    return (e2x - 1.0) / (e2x + 1.0);
  }

  void _rebuildMerged() {
    final matAnim = widget.materializeAnimation;
    _merged = matAnim != null
        ? Listenable.merge([_bus, _touchPos, matAnim])
        : Listenable.merge([_bus, _touchPos]);
  }

  @override
  void initState() {
    super.initState();
    _rebuildMerged();
  }

  void _notifyBus() {
    // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
    _bus.notifyListeners();
  }

  void _ensureControllers() {
    if (_pressCtrl != null) return;
    _pressCtrl = AnimationController.unbounded(vsync: this, value: 0.0)
      ..addListener(_notifyBus);
    _offsetXCtrl = AnimationController.unbounded(vsync: this, value: 0.0)
      ..addListener(_notifyBus);
    _offsetYCtrl = AnimationController.unbounded(vsync: this, value: 0.0)
      ..addListener(_notifyBus);
  }

  void _animateSpring(AnimationController ctrl, double target) {
    if (mounted && MediaQuery.disableAnimationsOf(context)) {
      ctrl.value = 0.0;
      return;
    }
    ctrl.animateWith(
      SpringSimulation(
        _kyantSpring,
        ctrl.value,
        target,
        ctrl.velocity,
        tolerance: const Tolerance(distance: 0.002, velocity: 0.01),
      ),
    );
  }

  void _engage() {
    if (_engaged || !mounted) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _engaged = true;
      _didEngage = true;
      return;
    }
    _engaged = true;
    _didEngage = true;
    _ensureControllers();
    _animateSpring(_pressCtrl!, 1.0);
  }

  void _release({bool force = false}) {
    if (_activePointer == null && !force) return;
    _activePointer = null;
    _engaged = false;
    if (_pressCtrl != null) _animateSpring(_pressCtrl!, 0.0);
    if (_offsetXCtrl != null) _animateSpring(_offsetXCtrl!, 0.0);
    if (_offsetYCtrl != null) _animateSpring(_offsetYCtrl!, 0.0);
  }

  void _quickPulse() {
    if (!mounted || MediaQuery.disableAnimationsOf(context)) return;
    _ensureControllers();
    _pressCtrl!.animateWith(
      SpringSimulation(
        _kyantSpring,
        _pressCtrl!.value,
        0.0,
        10.5,
        tolerance: const Tolerance(distance: 0.002, velocity: 0.01),
      ),
    );
  }

  @override
  void didUpdateWidget(covariant GrassBagWebInteractiveGlassButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.materializeAnimation != widget.materializeAnimation) {
      _rebuildMerged();
    }
    if ((oldWidget.enabled && !widget.enabled) ||
        (!oldWidget.suppressStretch && widget.suppressStretch)) {
      _release(force: true);
    }
  }

  @override
  void dispose() {
    _pressCtrl?.dispose();
    _offsetXCtrl?.dispose();
    _offsetYCtrl?.dispose();
    _touchPos.dispose();
    _bus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active = widget.enabled && widget.onTap != null;
    final Widget paddedChild = widget.padding != null
        ? Padding(padding: widget.padding!, child: widget.child)
        : widget.child;
    final Widget innerContent;
    if (widget.width != null) {
      innerContent = SizedBox(
        width: widget.width,
        height: widget.height,
        child: Align(alignment: widget.alignment, child: paddedChild),
      );
    } else if (widget.height != null) {
      innerContent = ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: widget.height!,
          maxHeight: widget.height!,
        ),
        child: Center(widthFactor: 1.0, child: paddedChild),
      );
    } else {
      innerContent = paddedChild;
    }

    final animatedGlass = ListenableBuilder(
      listenable: _merged,
      child: innerContent,
      builder: (context, child) {
        final p = (_pressCtrl?.value ?? 0.0).clamp(-0.22, 1.35);
        final dx = _offsetXCtrl?.value ?? 0.0;
        final dy = _offsetYCtrl?.value ?? 0.0;
        final atRest = p.abs() < 0.002 && dx.abs() < 0.05 && dy.abs() < 0.05;
        final matVis =
            (widget.materializeAnimation?.value ?? widget.visibility)
                .clamp(0.0, 1.0);
        final contentAlpha = (matVis * (active ? 1.0 : 0.45)).clamp(0.0, 1.0);
        final visualChild = contentAlpha >= 0.999
            ? child!
            : Opacity(opacity: contentAlpha, child: child!);

        final glass = GrassBagWebLiquidGlass(
          style: widget.style,
          isCapsule: widget.isCapsule,
          isCircle: widget.isCircle,
          borderRadius: widget.borderRadius,
          visibility: matVis * (active ? 1.0 : 0.72),
          pressPos: _touchPos.value,
          pressIntensity: p.clamp(0.0, 1.0),
          clipBehavior: widget.clipBehavior,
          child: visualChild,
        );

        if (atRest || widget.suppressStretch) {
          return glass;
        }
        final rb = context.findRenderObject();
        final measured = rb is RenderBox && rb.hasSize ? rb.size : null;
        final h = widget.height ?? measured?.height ?? 44.0;
        final w = widget.width ?? measured?.width ?? (h * 2.2);
        final minDim = math.min(w, h);
        final baseScale = 1.0 + (3.2 / math.max(h, 24.0)) * p;
        final tx = minDim * _tanh(0.045 * dx / math.max(minDim, 1.0));
        final ty = minDim * _tanh(0.045 * dy / math.max(minDim, 1.0));
        final mat = Matrix4.identity()
          ..translateByDouble(tx, ty, 0.0, 1.0)
          ..scaleByDouble(baseScale.clamp(0.94, 1.10),
              baseScale.clamp(0.94, 1.10), 1.0, 1.0);
        return Transform(
          alignment: Alignment.center,
          transform: mat,
          child: glass,
        );
      },
    );

    return IgnorePointer(
      ignoring: !active,
      child: MouseRegion(
        cursor: active ? SystemMouseCursors.click : SystemMouseCursors.basic,
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: active
              ? (e) {
                  if (_activePointer != null) return;
                  _activePointer = e.pointer;
                  _startPos = e.localPosition;
                  _touchPos.value = e.localPosition;
                  _engaged = false;
                  _didEngage = false;
                  _inScrollable = Scrollable.maybeOf(context) != null;
                  if (!_inScrollable) _engage();
                }
              : null,
          onPointerMove: active
              ? (e) {
                  if (_activePointer != e.pointer) return;
                  final delta = e.localPosition - _startPos;
                  if (_inScrollable && delta.distance > 11.0) {
                    _release();
                    return;
                  }
                  if (!_engaged) return;
                  _touchPos.value = e.localPosition;
                  if (!_inScrollable && _offsetXCtrl != null) {
                    _offsetXCtrl!.value = delta.dx.clamp(-64.0, 64.0);
                    _offsetYCtrl!.value = delta.dy.clamp(-64.0, 64.0);
                  }
                }
              : null,
          onPointerUp: active
              ? (e) {
                  if (_activePointer == e.pointer) _release();
                }
              : null,
          onPointerCancel: active
              ? (e) {
                  if (_activePointer == e.pointer) _release();
                }
              : null,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: active
                ? () {
                    if (!_didEngage) _quickPulse();
                    if (widget.haptic) HapticFeedback.lightImpact();
                    widget.onTap?.call();
                  }
                : null,
            child: animatedGlass,
          ),
        ),
      ),
    );
  }
}

/// Web / Non-Impeller 1:1 Android `KyantLiquidSwitch` with local backdrop-refracting
/// lifted 7-band chromatic crystal droplet during press/drag (zero shader cost at rest!).
class GrassBagWebLiquidSwitch extends StatefulWidget {
  const GrassBagWebLiquidSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    required this.activeColor,
    required this.inactiveColor,
    this.opticalStrength = 0.50,
    this.reduceDispersion = false,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final Color activeColor;
  final Color inactiveColor;
  final double opticalStrength;
  final bool reduceDispersion;

  @override
  State<GrassBagWebLiquidSwitch> createState() =>
      _GrassBagWebLiquidSwitchState();
}

class _GrassBagWebLiquidSwitchState extends State<GrassBagWebLiquidSwitch>
    with SingleTickerProviderStateMixin {
  late final KyantDampedDragController _drag;

  @override
  void initState() {
    super.initState();
    _drag = KyantDampedDragController(
      vsync: this,
      initialValue: widget.value ? 1.0 : 0.0,
      minValue: 0.0,
      maxValue: 1.0,
      initialScale: 1.0,
      pressedScale: 1.38,
    );
  }

  @override
  void didUpdateWidget(covariant GrassBagWebLiquidSwitch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value) {
      _drag.updateValue(
        widget.value ? 1.0 : 0.0,
        reduceMotion: MediaQuery.disableAnimationsOf(context),
        trackVelocity: false,
      );
    }
  }

  @override
  void dispose() {
    _drag.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final enabled = widget.onChanged != null;
    const width = 60.0;
    const height = 28.0;
    const thumbW = 37.0;
    const thumbH = 24.0;
    const travel = width - thumbW - 4.0;

    return Semantics(
      toggled: widget.value,
      enabled: enabled,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled
              ? () {
                  HapticFeedback.selectionClick();
                  widget.onChanged!(!widget.value);
                }
              : null,
          onHorizontalDragStart: enabled
              ? (_) {
                  _drag.press(
                    reduceMotion: MediaQuery.disableAnimationsOf(context),
                  );
                }
              : null,
          onHorizontalDragUpdate: enabled
              ? (d) {
                  final next =
                      (_drag.value + d.delta.dx / travel).clamp(0.0, 1.0);
                  _drag.updateValue(
                    next,
                    reduceMotion: MediaQuery.disableAnimationsOf(context),
                  );
                }
              : null,
          onHorizontalDragEnd: enabled
              ? (d) {
                  final target = _drag.value >= 0.5;
                  _drag.settleTo(
                    target ? 1.0 : 0.0,
                    reduceMotion: MediaQuery.disableAnimationsOf(context),
                  );
                  if (target != widget.value) {
                    HapticFeedback.selectionClick();
                    widget.onChanged!(target);
                  }
                }
              : null,
          onHorizontalDragCancel: enabled
              ? () => _drag.settleTo(
                    widget.value ? 1.0 : 0.0,
                    reduceMotion: MediaQuery.disableAnimationsOf(context),
                  )
              : null,
          child: Opacity(
            opacity: enabled ? 1.0 : 0.48,
            child: ListenableBuilder(
              listenable: _drag,
              builder: (context, _) {
                final v = _drag.value.clamp(0.0, 1.0);
                final p = _drag.pressProgress.clamp(0.0, 1.0);
                final trackColor =
                    Color.lerp(widget.inactiveColor, widget.activeColor, v)!;
                final thumbLeft = 2.0 + travel * v;

                final Widget thumb = p > 0.02
                    ? GrassBagWebLiquidGlass(
                        isCapsule: true,
                        markAsGlassAncestor: false,
                        style: GrassBagWebGlassStyle.liftedLens(
                          t,
                          pressProgress: p,
                          baseRefractionHeight: 8.5,
                          baseRefractionAmount: 15.0,
                          opticalStrength: widget.opticalStrength,
                          reduceDispersion: widget.reduceDispersion,
                        ),
                        child: const SizedBox(width: thumbW, height: thumbH),
                      )
                    : Container(
                        width: thumbW,
                        height: thumbH,
                        decoration: ShapeDecoration(
                          color: Colors.white,
                          shape: const StadiumBorder(),
                          shadows: [
                            BoxShadow(
                              color: Colors.black
                                  .withValues(alpha: t.isDark ? 0.24 : 0.14),
                              blurRadius: 6,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                      );

                return GrassBagWebBackdropScope(
                  registerGlobally: false,
                  enabled: p > 0.02,
                  child: SizedBox(
                    width: width,
                    height: height,
                    child: Stack(
                      clipBehavior: Clip.none,
                      alignment: Alignment.centerLeft,
                      children: [
                        Positioned.fill(
                          child: DecoratedBox(
                            decoration: ShapeDecoration(
                              color: trackColor,
                              shape: const StadiumBorder(),
                            ),
                          ),
                        ),
                        Positioned(
                          left: thumbLeft,
                          top: (height - thumbH) * 0.5,
                          child: Transform.scale(
                            scaleX: _drag.scaleX.clamp(0.92, 1.42),
                            scaleY: _drag.scaleY.clamp(0.92, 1.42),
                            child: thumb,
                          ),
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

/// Web / Non-Impeller 1:1 Android `KyantLiquidSlider` with lifted 7-band
/// chromatic magnifying droplet during drag.
class GrassBagWebLiquidSlider extends StatefulWidget {
  const GrassBagWebLiquidSlider({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    this.divisions,
    required this.activeColor,
    required this.inactiveColor,
    this.opticalStrength = 0.50,
    this.reduceDispersion = false,
    required this.onChanged,
    this.onChangeEnd,
  });

  final double value;
  final double min;
  final double max;
  final int? divisions;
  final Color activeColor;
  final Color inactiveColor;
  final double opticalStrength;
  final bool reduceDispersion;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeEnd;

  @override
  State<GrassBagWebLiquidSlider> createState() =>
      _GrassBagWebLiquidSliderState();
}

class _GrassBagWebLiquidSliderState extends State<GrassBagWebLiquidSlider>
    with SingleTickerProviderStateMixin {
  late final KyantDampedDragController _drag;

  double get _norm {
    final span = math.max(widget.max - widget.min, 0.0001);
    return ((widget.value - widget.min) / span).clamp(0.0, 1.0);
  }

  @override
  void initState() {
    super.initState();
    _drag = KyantDampedDragController(
      vsync: this,
      initialValue: _norm,
      minValue: 0.0,
      maxValue: 1.0,
      initialScale: 1.0,
      pressedScale: 1.38,
    );
  }

  bool _dragging = false;

  @override
  void didUpdateWidget(covariant GrassBagWebLiquidSlider oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((oldWidget.value - widget.value).abs() > 0.0001 && !_dragging) {
      _drag.updateValue(
        _norm,
        reduceMotion: MediaQuery.disableAnimationsOf(context),
        trackVelocity: false,
      );
    }
  }

  @override
  void dispose() {
    _drag.dispose();
    super.dispose();
  }

  double _quantize(double norm) {
    final raw = widget.min + norm.clamp(0.0, 1.0) * (widget.max - widget.min);
    final div = widget.divisions;
    if (div == null || div <= 0) return raw.clamp(widget.min, widget.max);
    final step = (widget.max - widget.min) / div;
    return (((raw - widget.min) / step).round() * step + widget.min)
        .clamp(widget.min, widget.max);
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final enabled = widget.onChanged != null;
    const thumbW = 34.0;
    const thumbH = 22.0;

    return SizedBox(
      height: 44.0,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final trackW = math.max(1.0, constraints.maxWidth - thumbW);
          double normForDx(double dx) =>
              ((dx - thumbW * 0.5) / trackW).clamp(0.0, 1.0);

          return Opacity(
            opacity: enabled ? 1.0 : 0.45,
            child: MouseRegion(
              cursor:
                  enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: enabled
                    ? (d) {
                        final q = _quantize(normForDx(d.localPosition.dx));
                        final qNorm = ((q - widget.min) /
                                math.max(widget.max - widget.min, 0.0001))
                            .clamp(0.0, 1.0);
                        _drag.updateValue(
                          qNorm,
                          reduceMotion:
                              MediaQuery.disableAnimationsOf(context),
                          trackVelocity: false,
                        );
                        HapticFeedback.selectionClick();
                        widget.onChanged?.call(q);
                        widget.onChangeEnd?.call(q);
                      }
                    : null,
                onHorizontalDragStart: enabled
                    ? (d) {
                        _dragging = true;
                        final rm = MediaQuery.disableAnimationsOf(context);
                        _drag.press(reduceMotion: rm);
                        final n = normForDx(d.localPosition.dx);
                        _drag.updateValue(n, reduceMotion: rm);
                        widget.onChanged?.call(_quantize(n));
                      }
                    : null,
                onHorizontalDragUpdate: enabled
                    ? (d) {
                        final n = normForDx(d.localPosition.dx);
                        _drag.updateValue(
                          n,
                          reduceMotion:
                              MediaQuery.disableAnimationsOf(context),
                        );
                        widget.onChanged?.call(_quantize(n));
                      }
                    : null,
                onHorizontalDragEnd: enabled
                    ? (_) {
                        _dragging = false;
                        final q = _quantize(_drag.value);
                        final qNorm = ((q - widget.min) /
                                math.max(widget.max - widget.min, 0.0001))
                            .clamp(0.0, 1.0);
                        _drag.settleTo(
                          qNorm,
                          reduceMotion:
                              MediaQuery.disableAnimationsOf(context),
                        );
                        widget.onChangeEnd?.call(q);
                      }
                    : null,
                onHorizontalDragCancel: enabled
                    ? () {
                        _dragging = false;
                        _drag.settleTo(
                          _norm,
                          reduceMotion:
                              MediaQuery.disableAnimationsOf(context),
                        );
                      }
                    : null,
                child: ListenableBuilder(
                  listenable: _drag,
                  builder: (context, _) {
                    final v = _drag.value.clamp(0.0, 1.0);
                    final p = _drag.pressProgress.clamp(0.0, 1.0);
                    final left = v * trackW;

                    final Widget thumb = p > 0.02
                        ? GrassBagWebLiquidGlass(
                            isCapsule: true,
                            markAsGlassAncestor: false,
                            style: GrassBagWebGlassStyle.liftedLens(
                              t,
                              pressProgress: p,
                              baseRefractionHeight: 8.5,
                              baseRefractionAmount: 14.0,
                              opticalStrength: widget.opticalStrength,
                              reduceDispersion: widget.reduceDispersion,
                            ),
                            child: const SizedBox(width: thumbW, height: thumbH),
                          )
                        : Container(
                            width: thumbW,
                            height: thumbH,
                            decoration: ShapeDecoration(
                              color: Colors.white,
                              shape: const StadiumBorder(),
                              shadows: [
                                BoxShadow(
                                  color: Colors.black
                                      .withValues(alpha: t.isDark ? 0.24 : 0.14),
                                  blurRadius: 6,
                                  offset: const Offset(0, 2),
                                ),
                              ],
                            ),
                          );

                    return GrassBagWebBackdropScope(
                      registerGlobally: false,
                      enabled: p > 0.02,
                      child: Stack(
                        clipBehavior: Clip.none,
                        alignment: Alignment.centerLeft,
                        children: [
                          Positioned(
                            left: thumbW * 0.5,
                            right: thumbW * 0.5,
                            child: Container(
                              height: 6.0,
                              decoration: ShapeDecoration(
                                color: widget.inactiveColor,
                                shape: const StadiumBorder(),
                              ),
                              child: FractionallySizedBox(
                                alignment: Alignment.centerLeft,
                                widthFactor: v,
                                child: DecoratedBox(
                                  decoration: ShapeDecoration(
                                    color: widget.activeColor,
                                    shape: const StadiumBorder(),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          Positioned(
                            left: left,
                            child: Transform.scale(
                              scaleX: _drag.scaleX.clamp(0.92, 1.40),
                              scaleY: _drag.scaleY.clamp(0.92, 1.40),
                              child: thumb,
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// Web / Non-Impeller 1:1 Android `KyantLiquidSegmentedControl` with smooth
/// spring selection pill + lifted crystal magnifying droplet on drag.
class GrassBagWebLiquidSegmentedControl extends StatefulWidget {
  const GrassBagWebLiquidSegmentedControl({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
    required this.selectedStyle,
    required this.unselectedStyle,
    required this.bgColor,
    required this.indicatorColor,
    this.height = 36.0,
    this.opticalStrength = 0.50,
    this.reduceDispersion = false,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final TextStyle selectedStyle;
  final TextStyle unselectedStyle;
  final Color bgColor;
  final Color indicatorColor;
  final double height;
  final double opticalStrength;
  final bool reduceDispersion;

  @override
  State<GrassBagWebLiquidSegmentedControl> createState() =>
      _GrassBagWebLiquidSegmentedControlState();
}

class _GrassBagWebLiquidSegmentedControlState
    extends State<GrassBagWebLiquidSegmentedControl>
    with SingleTickerProviderStateMixin {
  late final KyantDampedDragController _drag;

  int get _maxIdx => math.max(0, widget.labels.length - 1);

  @override
  void initState() {
    super.initState();
    final safeIdx = widget.selectedIndex.clamp(0, _maxIdx);
    _drag = KyantDampedDragController(
      vsync: this,
      initialValue: safeIdx.toDouble(),
      minValue: 0.0,
      maxValue: _maxIdx.toDouble(),
      initialScale: 1.0,
      pressedScale: 1.12,
    );
  }

  bool _dragging = false;

  @override
  void didUpdateWidget(covariant GrassBagWebLiquidSegmentedControl oldWidget) {
    super.didUpdateWidget(oldWidget);
    final safeIdx = widget.selectedIndex.clamp(0, _maxIdx);
    final reduce = MediaQuery.disableAnimationsOf(context);
    if (oldWidget.labels.length != widget.labels.length) {
      _drag.updateRange(
        0.0,
        _maxIdx.toDouble(),
        safeIdx.toDouble(),
        reduceMotion: reduce,
      );
    } else if (oldWidget.selectedIndex != widget.selectedIndex && !_dragging) {
      _drag.updateValue(
        safeIdx.toDouble(),
        reduceMotion: reduce,
        trackVelocity: false,
      );
    }
  }

  @override
  void dispose() {
    _drag.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final count = widget.labels.length;
    if (count == 0) return const SizedBox.shrink();

    return SizedBox(
      height: widget.height,
      child: LayoutBuilder(
        builder: (context, constraints) {
          const pad = 3.0;
          final innerW = math.max(1.0, constraints.maxWidth - pad * 2);
          final segW = innerW / count;

          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragStart: (_) {
              _dragging = true;
              _drag.press(
                reduceMotion: MediaQuery.disableAnimationsOf(context),
              );
            },
            onHorizontalDragUpdate: (d) {
              final next =
                  (_drag.value + d.delta.dx / segW).clamp(0.0, count - 1.0);
              _drag.updateValue(
                next,
                reduceMotion: MediaQuery.disableAnimationsOf(context),
              );
            },
            onHorizontalDragEnd: (_) {
              _dragging = false;
              final target = _drag.value.round().clamp(0, count - 1);
              _drag.settleTo(
                target.toDouble(),
                reduceMotion: MediaQuery.disableAnimationsOf(context),
              );
              if (target != widget.selectedIndex) {
                widget.onSelected(target);
              }
            },
            onHorizontalDragCancel: () {
              _dragging = false;
              _drag.settleTo(
                widget.selectedIndex.clamp(0, count - 1).toDouble(),
                reduceMotion: MediaQuery.disableAnimationsOf(context),
              );
            },
            child: ListenableBuilder(
              listenable: _drag,
              builder: (context, _) {
                final pos = _drag.value.clamp(0.0, (count - 1).toDouble());
                final p = _drag.pressProgress.clamp(0.0, 1.0);

                final Widget indicator = p > 0.02
                    ? GrassBagWebLiquidGlass(
                        isCapsule: true,
                        markAsGlassAncestor: false,
                        style: GrassBagWebGlassStyle.liftedLens(
                          t,
                          pressProgress: p,
                          baseRefractionHeight: 7.5,
                          baseRefractionAmount: 13.0,
                          opticalStrength: widget.opticalStrength,
                          reduceDispersion: widget.reduceDispersion,
                          meltWhiteSurface: !t.isDark,
                        ),
                        child: SizedBox(
                          width: segW,
                          height: widget.height - pad * 2,
                        ),
                      )
                    : Container(
                        width: segW,
                        height: widget.height - pad * 2,
                        decoration: ShapeDecoration(
                          color: widget.indicatorColor,
                          shape: const StadiumBorder(),
                          shadows: [
                            BoxShadow(
                              color: Colors.black
                                  .withValues(alpha: t.isDark ? 0.22 : 0.08),
                              blurRadius: 6,
                              offset: const Offset(0, 1.5),
                            ),
                          ],
                        ),
                      );

                return GrassBagWebBackdropScope(
                  registerGlobally: false,
                  enabled: p > 0.02,
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: widget.bgColor,
                      shape: const StadiumBorder(),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(pad),
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Positioned(
                            left: pos * segW,
                            top: 0,
                            bottom: 0,
                            child: Transform.scale(
                              scaleX: _drag.scaleX.clamp(0.95, 1.14),
                              scaleY: _drag.scaleY.clamp(0.95, 1.14),
                              child: indicator,
                            ),
                          ),
                          Row(
                            children: [
                              for (int i = 0; i < count; i++)
                                Expanded(
                                  child: MouseRegion(
                                    cursor: SystemMouseCursors.click,
                                    child: GestureDetector(
                                      behavior: HitTestBehavior.opaque,
                                      onTap: () => widget.onSelected(i),
                                      child: Center(
                                        child: Text(
                                          widget.labels[i],
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: i ==
                                                  widget.selectedIndex
                                                      .clamp(0, count - 1)
                                              ? widget.selectedStyle
                                              : widget.unselectedStyle,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          );
        },
      ),
    );
  }
}
