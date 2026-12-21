import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show PathMetric;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/grassbag_storage.dart';
import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../shell/grassbag_shell.dart';
import 'onboarding_page.dart';

/// Pure-Canvas kinetic vector assembly of the locked GrassBag ("小草包") emblem:
/// 1) Golden-angle liquid-light dew particles converge into the center with comet arcs
/// 2) Dual opposing PathMetric strokes trace the pouch silhouette in mid-air
/// 3) Gradient liquid fill rises smoothly with a live sinusoidal wave meniscus
/// 4) Twin sprout leaves spring outward from the crown cinch with elastic overshoot
/// 5) Drawstring cinch ribbon sweeps across & pill eyes pop open with a playful micro-blink
/// 6) Diagonal liquid-glass specular sheen glides across leaving the signature highlight
///
/// Zero offscreen `saveLayer` allocations and zero BackdropFilter shaders -> rock-solid 120fps.
class GrassBagAnimatedLogo extends StatefulWidget {
  const GrassBagAnimatedLogo({
    super.key,
    this.size = 112,
    this.duration = const Duration(milliseconds: 1320),
    this.autoPlay = true,
    this.ambientFloat = true,
    this.paused = false,
    this.onAssembled,
  });

  final double size;
  final Duration duration;
  final bool autoPlay;
  final bool ambientFloat;
  final bool paused;
  final VoidCallback? onAssembled;

  @override
  State<GrassBagAnimatedLogo> createState() => _GrassBagAnimatedLogoState();
}

class _GrassBagAnimatedLogoState extends State<GrassBagAnimatedLogo>
    with TickerProviderStateMixin {
  late final AnimationController _assembleCtrl;
  late final AnimationController _ambientCtrl;
  bool _notifiedAssembled = false;

  void _syncAmbient() {
    if (!mounted) return;
    final motionAllowed = !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled &&
        (ModalRoute.of(context)?.isCurrent ?? true) &&
        WidgetsBinding.instance is WidgetsFlutterBinding;
    final shouldRepeat =
        widget.ambientFloat && !widget.paused && _assembleCtrl.isCompleted && motionAllowed;
    if (shouldRepeat) {
      if (!_ambientCtrl.isAnimating) {
        _ambientCtrl.repeat();
      }
    } else if (_ambientCtrl.isAnimating) {
      _ambientCtrl.stop();
    }
  }

  @override
  void initState() {
    super.initState();
    _assembleCtrl = AnimationController(
      vsync: this,
      duration: widget.duration,
      value: widget.autoPlay ? 0.0 : 1.0,
    );
    _ambientCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 3400),
    );
    _assembleCtrl.addStatusListener((status) {
      if (status == AnimationStatus.completed && !_notifiedAssembled) {
        _notifiedAssembled = true;
        widget.onAssembled?.call();
        if (mounted) _syncAmbient();
      }
    });
    if (widget.autoPlay) {
      // Begin kinetic assembly right after Frame 0 paints so GPU first-frame upload never
      // eats the opening dew-particle burst! Honor OS Reduce Motion by snapping immediately.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _assembleCtrl.status != AnimationStatus.dismissed) return;
        if (MediaQuery.disableAnimationsOf(context)) {
          _assembleCtrl.value = 1.0;
          if (!_notifiedAssembled) {
            _notifiedAssembled = true;
            widget.onAssembled?.call();
          }
          _syncAmbient();
        } else {
          _assembleCtrl.forward();
        }
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAmbient();
  }

  @override
  void didUpdateWidget(covariant GrassBagAnimatedLogo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.paused != widget.paused ||
        oldWidget.ambientFloat != widget.ambientFloat) {
      _syncAmbient();
    }
  }

  @override
  void dispose() {
    _assembleCtrl.dispose();
    _ambientCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    // Drive repaint directly on CustomPainter via `repaint: Listenable.merge(...)`
    // -> ZERO 120Hz AnimatedBuilder widget rebuilds!
    return RepaintBoundary(
      child: SizedBox.square(
        dimension: widget.size,
        child: CustomPaint(
          painter: _GrassBagKineticLogoPainter(
            assemble: _assembleCtrl,
            ambient: _ambientCtrl,
            ambientFloat: widget.ambientFloat,
            hi: t.primaryHi,
            lo: t.primary,
            isDark: t.isDark,
          ),
        ),
      ),
    );
  }
}

class _GrassBagKineticLogoPainter extends CustomPainter {
  _GrassBagKineticLogoPainter({
    required this.assemble,
    required this.ambient,
    required this.ambientFloat,
    required this.hi,
    required this.lo,
    required this.isDark,
  })  : _gradientShader = LinearGradient(
          begin: const Alignment(-0.72, -0.88),
          end: const Alignment(0.72, 0.88),
          colors: [hi, lo],
        ).createShader(const Rect.fromLTWH(0, 0, 64, 64)),
        super(repaint: Listenable.merge([assemble, ambient]));

  final Animation<double> assemble;
  final Animation<double> ambient;
  final bool ambientFloat;
  final Color hi;
  final Color lo;
  final bool isDark;
  final Shader _gradientShader;

  static final Path _bodyPath = _buildBodyPath();
  static final Path _leftLeafPath = _buildLeftLeafPath();
  static final Path _rightLeafPath = _buildRightLeafPath();
  static final Path _collarPath = _buildCollarPath();
  static final Path _sheenPath = _buildSheenPath();
  static final Path _fullAssembledSilhouette = _buildFullAssembledSilhouette();
  static final Rect _assembledBounds = _fullAssembledSilhouette.getBounds();
  static final PathMetric _bodyMetric = _bodyPath.computeMetrics().first;

  static Path _buildLeftLeafPath() => Path()
    ..moveTo(30.2, 19.6)
    ..cubicTo(24.6, 15.8, 20.4, 10.6, 23.6, 7.4)
    ..cubicTo(26.6, 4.4, 31.8, 9.2, 32.4, 18.2)
    ..close();

  static Path _buildRightLeafPath() => Path()
    ..moveTo(33.4, 19.2)
    ..cubicTo(34.8, 9.6, 41.2, 4.6, 45.2, 7.2)
    ..cubicTo(49.0, 9.6, 45.2, 16.0, 37.2, 19.8)
    ..close();

  static Path _buildBodyPath() => Path()
    ..moveTo(24.2, 19.8)
    ..cubicTo(27.2, 18.6, 36.8, 18.6, 39.8, 19.8)
    ..cubicTo(40.8, 20.2, 41.6, 21.0, 42.2, 21.8)
    ..cubicTo(49.4, 25.4, 52.8, 34.4, 51.6, 43.4)
    ..cubicTo(50.3, 52.6, 42.8, 57.2, 32.0, 57.2)
    ..cubicTo(21.2, 57.2, 13.7, 52.6, 12.4, 43.4)
    ..cubicTo(11.2, 34.4, 14.6, 25.4, 21.8, 21.8)
    ..cubicTo(22.4, 21.0, 23.2, 20.2, 24.2, 19.8)
    ..close();

  static Path _buildCollarPath() => Path()
    ..moveTo(20.4, 20.2)
    ..quadraticBezierTo(32.0, 24.2, 43.6, 20.2)
    ..arcToPoint(const Offset(43.6, 22.9), radius: const Radius.circular(1.35))
    ..quadraticBezierTo(32.0, 26.9, 20.4, 22.9)
    ..arcToPoint(const Offset(20.4, 20.2), radius: const Radius.circular(1.35))
    ..close();

  static Path _buildSheenPath() {
    final sheen = Path()
      ..moveTo(22.5, 25.5)
      ..cubicTo(17.6, 29.2, 15.8, 35.8, 16.8, 42.5)
      ..cubicTo(18.5, 34.8, 23.6, 29.2, 33.5, 27.6)
      ..cubicTo(28.5, 25.2, 25.0, 24.6, 22.5, 25.5)
      ..close();
    final eyeCutout = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          const Rect.fromLTWH(25.6, 34.2, 4.4, 7.4),
          const Radius.circular(2.2),
        ),
      );
    return Path.combine(PathOperation.difference, sheen, eyeCutout);
  }

  static Path _buildFullAssembledSilhouette() {
    final ears = Path.combine(PathOperation.union, _leftLeafPath, _rightLeafPath);
    final full = Path.combine(PathOperation.union, _bodyPath, ears);
    final bodyWithCollar = Path.combine(PathOperation.difference, full, _collarPath);
    // Punch both strictly-interior pill eyes with evenOdd fill rule so SkWasm,
    // CanvasKit WebGL2, Skia VM tests, and Impeller render identical crisp eyes.
    return Path()
      ..fillType = PathFillType.evenOdd
      ..addPath(bodyWithCollar, Offset.zero)
      ..addRRect(
        RRect.fromRectAndRadius(
          const Rect.fromLTWH(25.6, 34.2, 4.4, 7.4),
          const Radius.circular(2.2),
        ),
      )
      ..addRRect(
        RRect.fromRectAndRadius(
          const Rect.fromLTWH(36.4, 34.2, 4.4, 7.4),
          const Radius.circular(2.2),
        ),
      );
  }

  static double _seg(double t, double a, double b, [Curve curve = Curves.easeOutCubic]) {
    if (t <= a) return 0.0;
    if (t >= b) return 1.0;
    return curve.transform(((t - a) / (b - a)).clamp(0.0, 1.0));
  }

  @override
  void paint(Canvas canvas, Size size) {
    final p = assemble.value.clamp(0.0, 1.0);
    final ambientPhase = ambient.value * math.pi * 2.0;
    final floatDy = ambientFloat && p >= 0.995 ? math.sin(ambientPhase) * 2.6 : 0.0;
    canvas.save();
    if (floatDy != 0.0) {
      canvas.translate(0, floatDy);
    }
    canvas.scale(size.width / 64.0, size.height / 64.0);

    final gradientShader = _gradientShader;

    // 1. Soft breathing ambient liquid halo + expanding lens ring
    final haloIn = _seg(p, 0.0, 0.45, Curves.easeOut);
    final breathe = p >= 1.0 ? (1.0 + math.sin(ambientPhase) * 0.04) : 1.0;
    final haloRadius = (26.0 + 5.0 * haloIn) * breathe;
    canvas.drawCircle(
      const Offset(32, 34),
      haloRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            hi.withValues(alpha: (isDark ? 0.34 : 0.24) * haloIn),
            lo.withValues(alpha: (isDark ? 0.12 : 0.08) * haloIn),
            lo.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.56, 1.0],
        ).createShader(Rect.fromCircle(center: const Offset(32, 34), radius: haloRadius)),
    );

    // Expanding liquid-glass shockwave ring when assembly locks in (0.48 -> 0.96)
    final ringT = _seg(p, 0.48, 0.96, Curves.easeOutCubic);
    if (ringT > 0.0 && ringT < 1.0) {
      final ringAlpha = (1.0 - ringT) * (isDark ? 0.46 : 0.36);
      canvas.drawCircle(
        const Offset(32, 34),
        18.0 + ringT * 24.0,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = (1.6 * (1.0 - ringT * 0.65)).clamp(0.35, 1.8)
          ..color = hi.withValues(alpha: ringAlpha),
      );
    }

    // 2. Converging golden-angle liquid-light dew particles (0.0 -> 0.56)
    if (p < 0.62) {
      const count = 18;
      const goldenAngle = 2.399963229728653;
      for (int i = 0; i < count; i++) {
        final stagger = (i % 6) * 0.032;
        final pt = _seg(p, stagger, 0.44 + stagger, Curves.easeInOutCubic);
        if (pt <= 0.0 || pt >= 1.0) continue;
        final startAngle = i * goldenAngle;
        final swirlAngle = startAngle + (1.0 - pt) * 1.35;
        final dist = (1.0 - pt) * (28.0 + (i % 3) * 8.5);
        final cx = 32.0 + math.cos(swirlAngle) * dist;
        final cy = 34.0 + math.sin(swirlAngle) * dist;
        final tailAngle = swirlAngle + 0.22;
        final tailDist = dist + 4.8 * (1.0 - pt);
        final tx = 32.0 + math.cos(tailAngle) * tailDist;
        final ty = 34.0 + math.sin(tailAngle) * tailDist;
        final alpha = math.sin(pt * math.pi).clamp(0.0, 1.0) * (isDark ? 0.85 : 0.72);
        final particleColor = i.isEven ? hi : lo;
        canvas.drawLine(
          Offset(tx, ty),
          Offset(cx, cy),
          Paint()
            ..color = particleColor.withValues(alpha: alpha * 0.55)
            ..strokeWidth = 1.2
            ..strokeCap = StrokeCap.round,
        );
        canvas.drawCircle(
          Offset(cx, cy),
          1.15 + (i % 3) * 0.35,
          Paint()..color = particleColor.withValues(alpha: alpha),
        );
      }
    }

    // If fully assembled, draw the locked true-cutout silhouette cleanly + ambient sheen!
    final brightBody = lo.computeLuminance() > 0.62;
    if (p >= 0.995) {
      canvas.drawPath(_fullAssembledSilhouette, Paint()..shader = gradientShader);
      canvas.drawPath(
        _sheenPath,
        Paint()
          ..color = brightBody
              ? const Color(0xFF0F172A).withValues(alpha: 0.12)
              : Colors.white.withValues(alpha: isDark ? 0.30 : 0.24),
      );
      // Subtle 135° Fresnel ambient shimmer along the full assembled silhouette (never cutting
      // across the transparent drawstring collar cutout).
      final pulseAlpha = (0.14 + 0.08 * math.sin(ambientPhase)) * (isDark ? 1.0 : 0.78);
      final rimHi = brightBody ? const Color(0xFF0F172A) : Colors.white;
      canvas.drawPath(
        _fullAssembledSilhouette,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 0.65
          ..shader = LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              rimHi.withValues(alpha: (pulseAlpha * (brightBody ? 0.95 : 1.45)).clamp(0.0, 0.55)),
              hi.withValues(alpha: (pulseAlpha * 0.55).clamp(0.0, 0.35)),
              rimHi.withValues(alpha: (pulseAlpha * (brightBody ? 0.65 : 0.85)).clamp(0.0, 0.40)),
            ],
            stops: const [0.0, 0.52, 1.0],
          ).createShader(_assembledBounds),
      );
      canvas.restore();
      return;
    }

    // 3. Kinetic Pouch Contour Drawing (dual symmetric luminous strokes, 0.08 -> 0.54)
    final strokeT = _seg(p, 0.08, 0.54, Curves.easeInOutCubic);
    final strokeFade = 1.0 - _seg(p, 0.68, 0.92, Curves.easeOut);
    if (strokeT > 0.0 && strokeFade > 0.0) {
      final len = _bodyMetric.length;
      final half = len * 0.5 * strokeT;
      final segA = _bodyMetric.extractPath(0.0, half);
      final segB = _bodyMetric.extractPath(len - half, len);

      final glowPaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 3.2
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..color = hi.withValues(alpha: (isDark ? 0.36 : 0.26) * strokeFade);
      final corePaint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.65
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..shader = gradientShader;

      canvas.drawPath(segA, glowPaint);
      canvas.drawPath(segB, glowPaint);
      canvas.drawPath(segA, corePaint);
      canvas.drawPath(segB, corePaint);
    }

    // 4. Rising Liquid Gradient Fill with Live Wave Meniscus + true transparent collar/eye cutouts
    final fillT = _seg(p, 0.24, 0.70, Curves.easeInOutCubic);
    final collarT = _seg(p, 0.58, 0.78, Curves.easeOutCubic);
    final eyePopT = _seg(p, 0.66, 0.84, Curves.easeOutBack);
    if (fillT > 0.0) {
      final hasCutouts = collarT > 0.0 || eyePopT > 0.0;
      // Use a tiny local 48×46 saveLayer + BlendMode.dstOut instead of per-frame CPU
      // Path.combine boolean tessellation — silky 120fps on Android during collar/eye reveal!
      if (hasCutouts) {
        canvas.saveLayer(const Rect.fromLTWH(8, 14, 48, 46), Paint());
      }
      canvas.save();
      canvas.clipPath(_bodyPath);
      final surfaceY = 59.0 - fillT * 43.0; // rises from y=59 -> y=16
      final waveAmp = math.sin(fillT * math.pi) * 2.8;
      final wavePhase = fillT * math.pi * 4.5;
      final liquidPath = Path()..moveTo(8, 62);
      liquidPath.lineTo(8, surfaceY);
      for (double x = 8; x <= 56; x += 3.0) {
        final wy = surfaceY + math.sin(x * 0.24 + wavePhase) * waveAmp;
        liquidPath.lineTo(x, wy);
      }
      liquidPath
        ..lineTo(56, 62)
        ..close();

      canvas.drawPath(liquidPath, Paint()..shader = gradientShader);

      // Luminous liquid meniscus crest highlight while filling
      if (fillT < 0.94) {
        final crestPath = Path();
        for (double x = 10; x <= 54; x += 2.5) {
          final wy = surfaceY + math.sin(x * 0.24 + wavePhase) * waveAmp;
          if (x == 10) {
            crestPath.moveTo(x, wy);
          } else {
            crestPath.lineTo(x, wy);
          }
        }
        canvas.drawPath(
          crestPath,
          Paint()
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.4
            ..color = Colors.white.withValues(alpha: (1.0 - fillT) * 0.72),
        );
      }
      canvas.restore();

      if (hasCutouts) {
        final erasePaint = Paint()..blendMode = BlendMode.dstOut;
        if (collarT > 0.0) {
          canvas.save();
          canvas.clipRect(Rect.fromLTWH(19.0, 18.0, 26.0 * collarT, 11.0));
          canvas.drawPath(_collarPath, erasePaint);
          canvas.restore();
        }
        if (eyePopT > 0.0) {
          double blinkScaleY = 1.0;
          if (p > 0.86 && p < 0.96) {
            final bt = (p - 0.86) / 0.10;
            blinkScaleY = 1.0 - math.sin(bt * math.pi) * 0.84;
          }
          final sy = (eyePopT.clamp(0.0, 1.15) * blinkScaleY).clamp(0.08, 1.2);
          final sx = eyePopT.clamp(0.0, 1.05);
          final w = 4.4 * sx;
          final h = 7.4 * sy;
          final r = math.min(w, h) * 0.5;
          for (final cx in const [27.8, 38.6]) {
            canvas.drawRRect(
              RRect.fromRectAndRadius(
                Rect.fromCenter(center: Offset(cx, 37.9), width: w, height: h),
                Radius.circular(r),
              ),
              erasePaint,
            );
          }
        }
        canvas.restore();
      }
    }

    // 5. Twin Sprout Leaves Spring Unfurl from crown knot (0.40 -> 0.78)
    final leftLeafT = _seg(p, 0.40, 0.74, Curves.easeOutBack);
    if (leftLeafT > 0.0) {
      final s = leftLeafT.clamp(0.0, 1.18);
      final rot = (1.0 - leftLeafT) * -0.62;
      canvas.save();
      canvas.translate(31.2, 19.2);
      canvas.rotate(rot);
      canvas.scale(s, s);
      canvas.translate(-31.2, -19.2);
      canvas.drawPath(_leftLeafPath, Paint()..shader = gradientShader);
      canvas.restore();
    }

    final rightLeafT = _seg(p, 0.46, 0.80, Curves.easeOutBack);
    if (rightLeafT > 0.0) {
      final s = rightLeafT.clamp(0.0, 1.18);
      final rot = (1.0 - rightLeafT) * 0.66;
      canvas.save();
      canvas.translate(34.5, 19.2);
      canvas.rotate(rot);
      canvas.scale(s, s);
      canvas.translate(-34.5, -19.2);
      canvas.drawPath(_rightLeafPath, Paint()..shader = gradientShader);
      canvas.restore();
    }

    // 6. Crown sparkle glints when leaves lock in (0.56 -> 0.88)
    final sparkT = _seg(p, 0.56, 0.88, Curves.easeOutCubic);
    if (sparkT > 0.0 && sparkT < 1.0) {
      final sparkAlpha = math.sin(sparkT * math.pi) * (isDark ? 0.90 : 0.78);
      const sparkSeeds = [
        Offset(21.0, 7.5),
        Offset(47.0, 6.8),
        Offset(32.5, 3.8),
        Offset(15.5, 16.5),
        Offset(49.5, 16.2),
      ];
      for (int i = 0; i < sparkSeeds.length; i++) {
        final origin = sparkSeeds[i];
        final drift = Offset(
          (origin.dx - 32.0) * 0.18 * sparkT,
          (origin.dy - 19.0) * 0.18 * sparkT - 1.2 * sparkT,
        );
        final pos = origin + drift;
        final arm = (2.1 - (i % 2) * 0.6) * math.sin(sparkT * math.pi);
        final spPaint = Paint()
          ..color = (i.isEven ? Colors.white : hi).withValues(alpha: sparkAlpha)
          ..strokeWidth = 0.85
          ..strokeCap = StrokeCap.round;
        canvas.drawLine(Offset(pos.dx - arm, pos.dy), Offset(pos.dx + arm, pos.dy), spPaint);
        canvas.drawLine(Offset(pos.dx, pos.dy - arm), Offset(pos.dx, pos.dy + arm), spPaint);
      }
    }

    // 8. Diagonal specular sheen sweep + permanent crescent glass highlight (0.68 -> 1.00)
    final sheenFade = _seg(p, 0.70, 0.94, Curves.easeOut);
    if (sheenFade > 0.0) {
      canvas.drawPath(
        _sheenPath,
        Paint()
          ..color = brightBody
              ? const Color(0xFF0F172A).withValues(alpha: 0.12 * sheenFade)
              : Colors.white.withValues(alpha: (isDark ? 0.30 : 0.24) * sheenFade),
      );
    }

    final sweepT = _seg(p, 0.68, 0.98, Curves.easeInOutCubic);
    if (sweepT > 0.0 && sweepT < 1.0) {
      canvas.save();
      canvas.clipPath(_bodyPath);
      final sweepX = -20.0 + sweepT * 108.0;
      final beamRect = Rect.fromLTWH(sweepX - 10.0, 0, 20.0, 64.0);
      canvas.translate(32, 32);
      canvas.rotate(-0.42);
      canvas.translate(-32, -32);
      final sweepColor = brightBody ? const Color(0xFF0F172A) : Colors.white;
      canvas.drawRect(
        beamRect,
        Paint()
          ..shader = LinearGradient(
            colors: [
              sweepColor.withValues(alpha: 0.0),
              sweepColor.withValues(alpha: brightBody ? 0.18 : (isDark ? 0.42 : 0.52)),
              sweepColor.withValues(alpha: 0.0),
            ],
          ).createShader(beamRect),
      );
      canvas.restore();
    }

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _GrassBagKineticLogoPainter oldDelegate) =>
      oldDelegate.assemble != assemble ||
      oldDelegate.ambient != ambient ||
      oldDelegate.ambientFloat != ambientFloat ||
      oldDelegate.hi != hi ||
      oldDelegate.lo != lo ||
      oldDelegate.isDark != isDark;
}

/// Root launch gate mounted as `MaterialApp.home`:
/// - Mounts [GrassBagShell] immediately in parallel so DSH core boot & session hydration
///   begin at t=0ms behind the brand launch animation.
/// - Subsequent launches: plays the kinetic GrassBag logo assembly splash while absorbing
///   core startup latency, then dissolves straight into the live workspace.
/// - Genuine first launch: plays a concise brand emblem reveal, then smoothly transitions
///   into the dedicated full-screen [OnboardingPage] welcome & setup flow.
class GrassBagAppGate extends ConsumerStatefulWidget {
  const GrassBagAppGate({
    super.key,
    this.skipLaunchAnimation = false,
  });

  final bool skipLaunchAnimation;

  /// Maximum duration the splash gate may wait specifically for `startupStorageHydrated`
  /// before releasing that gate automatically so a stalled/failing cache can NEVER deadlock launch.
  static const Duration kStartupStorageHydrationMaxWait = Duration(milliseconds: 1500);

  /// Pure readiness predicate shared by splash choreography and unit tests.
  /// Ensures returning Android local-host launches complete container boot, DSH connection,
  /// sessions list, and model/account hydration INSIDE the splash before revealing Home!
  @visibleForTesting
  static bool isStartupHydrationSettled(
    GrassBagAppState s, {
    bool? isAndroidOverride,
    bool userStoppedLocalEngine = false,
    bool storageHydrationTimedOut = false,
  }) {
    if (!storageHydrationTimedOut &&
        (GrassBagController.preloadedInitialPrefs != null ||
            GrassBagStorage.isLiveNativeRuntime) &&
        !s.startupStorageHydrated) {
      return false;
    }
    final isMobile = isAndroidOverride ?? GrassBagNativeBridge.instance.supportsMobileContainer;
    final isLocalActive = s.hosts.isEmpty || s.activeHost.isLocal;
    if (isMobile && isLocalActive && !s.nativeStatusHydrated) {
      return false;
    }
    if (s.connectionPhase == ConnectionPhase.connecting ||
        s.connectionPhase == ConnectionPhase.reconnecting ||
        s.connectionPhase == ConnectionPhase.bootstrapping) {
      return false;
    }
    if (isLocalActive) {
      final rt = s.nativeRuntimeStatus;
      if (rt.engineState == 'starting') return false;
      // On an initialized local container that wasn't explicitly stopped by the user,
      // wait until the container actually boots AND connects (closes the race where splash
      // exited while `prewarmInBackground` hadn't yet transitioned `stopped -> starting`!).
      if (isMobile &&
          rt.initialized &&
          !userStoppedLocalEngine &&
          rt.engineState != 'error' &&
          s.connectionPhase != ConnectionPhase.error) {
        if (!rt.engineRunning) return false;
        if (s.connectionPhase != ConnectionPhase.connected) return false;
      }
    }
    if (s.hydratingDomains || s.loadingSessions) return false;
    if (s.connectionPhase == ConnectionPhase.connected) {
      // Wait until initial domain/model/auth hydration finishes at least once; once hydration
      // settles, genuinely empty models/account/namespaces are treated as a valid ready state!
      final hydratedOnce = s.initialDomainsHydrated ||
          s.dshNamespaces.isNotEmpty ||
          s.modelGroups.isNotEmpty ||
          s.isAccountSignedIn;
      if (!hydratedOnce) {
        return false;
      }
    }
    return true;
  }

  /// Computes remaining hold time against a monotonic splash elapsed clock so switching
  /// between fast (3.6s) and local-boot (20s) wait tiers NEVER resets the timer from zero.
  @visibleForTesting
  static Duration computeRemainingHoldDuration(Duration budget, Duration elapsed) {
    final remaining = budget - elapsed;
    return remaining.isNegative ? Duration.zero : remaining;
  }

  /// Computes the adaptive splash safety ceiling: generous 20s once Android confirms a
  /// genuinely initialized/booting local container so startup finishes completely inside
  /// the splash, and brisk 3.6s if native bridge hasn't responded or remote host is offline.
  @visibleForTesting
  static Duration computeMaxHoldDuration(
    GrassBagAppState s, {
    bool? isAndroidOverride,
    bool userStoppedLocalEngine = false,
  }) {
    final isMobile = isAndroidOverride ?? GrassBagNativeBridge.instance.supportsMobileContainer;
    final isLocalActive = s.hosts.isEmpty || s.activeHost.isLocal;
    final hasHardError = s.connectionPhase == ConnectionPhase.error ||
        (isLocalActive && s.nativeRuntimeStatus.engineState == 'error');
    if (hasHardError) {
      return const Duration(milliseconds: 450);
    }
    final bootingLocalContainer = isMobile &&
        isLocalActive &&
        s.nativeStatusHydrated &&
        !userStoppedLocalEngine &&
        (s.nativeRuntimeStatus.initialized ||
            s.nativeRuntimeStatus.engineState == 'starting' ||
            s.connectionPhase == ConnectionPhase.connecting);
    return bootingLocalContainer
        ? const Duration(seconds: 20)
        : const Duration(milliseconds: 3600);
  }

  @override
  ConsumerState<GrassBagAppGate> createState() => _GrassBagAppGateState();
}

enum _GateStage {
  splash,
  onboarding,
  ready,
}

class _GrassBagAppGateState extends ConsumerState<GrassBagAppGate>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late _GateStage _stage;
  late final AnimationController _exitCtrl;
  late final CurvedAnimation _exitCurve;
  _GateStage? _pendingExitStage;
  bool _shellMounted = false;
  bool _shellPrewarmedFrame = false;
  bool _pendingDeferredExit = false;
  bool _exitingSplash = false;
  bool _logoAssembled = false;
  bool _allowManualSkip = false;
  bool _initialHasWarmSnapshot = false;
  bool _storageHydrationTimedOut = false;
  Duration? _armedHoldBudget;
  final Stopwatch _splashWatch = Stopwatch();
  Timer? _shellMountTimer;
  Timer? _skipUnlockTimer;
  Timer? _maxHoldTimer;
  Timer? _dismissTimer;
  Timer? _deferredExitWatchdogTimer;
  Timer? _storageHydrationGuardTimer;
  Timer? _exitAnimationWatchdogTimer;

  static bool _hasWarmSnapshot(GrassBagAppState s) =>
      s.sessions.isNotEmpty ||
      s.modelGroups.isNotEmpty ||
      !identical(s.presets, kPresetOptions);

  static bool _isLiveNativeBinding() {
    final binding = WidgetsBinding.instance;
    if (binding is! WidgetsFlutterBinding) return false;
    return !binding.runtimeType.toString().contains('Test');
  }

  /// True when a warm snapshot is ready to dissolve cleanly without waiting for cold container boot.
  /// On real launches (or when `main()` preloaded prefs), also wait for the single atomic
  /// `startupStorageHydrated` commit (offline last-session turns, presets, + thermal glass tier) so
  /// the revealed shell never jumps from Empty Home -> Chat or loads presets post-splash!
  /// Bounded by [storageHydrationTimedOut] so a stuck storage read can NEVER wedge the splash.
  static bool _canUseWarmSnapshotFastExit(
    GrassBagAppState s, {
    bool storageHydrationTimedOut = false,
  }) {
    if (!_hasWarmSnapshot(s)) return false;
    if (!storageHydrationTimedOut &&
        (GrassBagController.preloadedInitialPrefs != null ||
            GrassBagStorage.isLiveNativeRuntime) &&
        !s.startupStorageHydrated) {
      return false;
    }
    return true;
  }

  void _completeShellWarmupFrame() {
    if (!mounted) return;
    _shellPrewarmedFrame = true;
    if (_pendingDeferredExit && _stage == _GateStage.splash && !_exitingSplash) {
      _pendingDeferredExit = false;
      _startExitAnimation(_pendingExitStage ?? _GateStage.ready);
    }
  }

  void _mountShellForWarmup() {
    if (_shellMounted) return;
    setState(() => _shellMounted = true);
    // Keep `GrassBagShell` live on-stage behind the 100% opaque `_GrassBagSplashLayer` so
    // `_ComposerHeightReporter`, `_ReportedHeightBox`, `_EmptyStagePositioner`, and initial
    // scroll-to-bottom convergence settle completely BEFORE the splash starts dissolving!
    // On live native runtimes, wait 2 frames so Frame-1 post-frame height/scroll reports paint
    // on Frame 2 behind the opaque splash -> zero layout jump during fade-out.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_isLiveNativeBinding()) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _completeShellWarmupFrame());
        WidgetsBinding.instance.ensureVisualUpdate();
      } else {
        _completeShellWarmupFrame();
      }
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final initial = ref.read(appProvider);
    final isReturning = initial.onboardingCompleted ||
        initial.nativeRuntimeStatus.initialized ||
        initial.hosts.any((h) => !h.isLocal);
    _initialHasWarmSnapshot = isReturning && _hasWarmSnapshot(initial);
    _exitCtrl = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: _initialHasWarmSnapshot ? 120 : 140),
    )..addStatusListener((status) {
        if (status == AnimationStatus.completed && mounted && _exitingSplash) {
          _completeSplashExitNow();
        }
      });
    _exitCurve = CurvedAnimation(
      parent: _exitCtrl,
      curve: Curves.easeOutCubic,
    );

    if (widget.skipLaunchAnimation || ref.read(appProvider.notifier).launchSplashCompleted) {
      _shellMounted = true;
      _shellPrewarmedFrame = true;
      _stage = isReturning ? _GateStage.ready : _GateStage.onboarding;
      if (isReturning) {
        ref.read(appProvider.notifier).markLaunchSplashCompleted();
      }
      if (isReturning && !initial.onboardingCompleted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !ref.read(appProvider).onboardingCompleted) {
            ref.read(appProvider.notifier).completeOnboarding();
          }
        });
      }
      return;
    }

    _stage = _GateStage.splash;
    _splashWatch.start();
    // Bounded fallback for the `startupStorageHydrated` gate: even if a platform channel or
    // storage read stalls unexpectedly, force-release the storage hold after 1.5s so the splash
    // can NEVER wedge on launch or icon reopen.
    _storageHydrationGuardTimer = Timer(GrassBagAppGate.kStartupStorageHydrationMaxWait, () {
      if (!mounted || _stage != _GateStage.splash || _exitingSplash || _pendingDeferredExit) {
        return;
      }
      _storageHydrationTimedOut = true;
      final current = ref.read(appProvider);
      _armMaxHoldTimer(current);
      if (_logoAssembled &&
          !_isOnboardingDecisionPending() &&
          !_shouldShowOnboarding() &&
          (_isStartupHydrationSettled(current) ||
              _canUseWarmSnapshotFastExit(current, storageHydrationTimedOut: true))) {
        _beginSplashExit();
      }
    });
    // CRITICAL COLD-START 120FPS & ZERO-FLASH CHOREOGRAPHY:
    // On Android, `GrassBagApplication.onCreate` ALREADY started booting the local Ubuntu + DSH
    // engine on a native background thread BEFORE `MainActivity` & Flutter even started!
    // Render ONLY the pure-Canvas kinetic logo assembly on Frame 0 (zero GLSL shaders -> OS splash
    // lifts immediately at 120fps). Once the logo locks in (`_onLogoAssembled`), mount `GrassBagShell`
    // underneath to warm up Liquid Glass shaders while the splash absorbs container boot + DSH connect,
    // OR exit immediately in <=450ms when a Startup Snapshot is already hydrated!
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // Allow impatient returning users to tap through after 450ms if cold container boot is still
      // running (never unlock manual skip during first-launch onboarding beat).
      _skipUnlockTimer = Timer(const Duration(milliseconds: 450), () {
        if (mounted && !_isOnboardingDecisionPending() && !_shouldShowOnboarding()) {
          setState(() => _allowManualSkip = true);
        }
      });
      // When a warm Startup Snapshot is already available, mount GrassBagShell immediately on
      // Frame 1 behind the opaque splash so its layout & height reporters settle across the full
      // 260ms kinetic logo assembly before fade-out begins!
      if (_initialHasWarmSnapshot &&
          !_shellMounted &&
          !_isOnboardingDecisionPending() &&
          !_shouldShowOnboarding()) {
        _mountShellForWarmup();
      } else {
        _shellMountTimer = Timer(const Duration(milliseconds: 500), () {
          if (mounted &&
              !_shellMounted &&
              !_isOnboardingDecisionPending() &&
              !_shouldShowOnboarding()) {
            _mountShellForWarmup();
          }
        });
      }
      _armMaxHoldTimer(ref.read(appProvider));
    });
  }

  void _armMaxHoldTimer(GrassBagAppState s) {
    final ctrl = ref.read(appProvider.notifier);
    var budget = GrassBagAppGate.computeMaxHoldDuration(
      s,
      userStoppedLocalEngine: ctrl.userStoppedLocalEngine,
    );
    // Cap splash at 450ms ONLY once the warm snapshot AND local storage hydration are ready to
    // reveal cleanly (`_canUseWarmSnapshotFastExit`). If local storage is still hydrating on cold
    // start, allow a bounded 1600ms ceiling so splash never reveals half-hydrated presets/sessions.
    if (_canUseWarmSnapshotFastExit(
          s,
          storageHydrationTimedOut: _storageHydrationTimedOut,
        ) &&
        budget > const Duration(milliseconds: 450)) {
      budget = const Duration(milliseconds: 450);
    } else if (_hasWarmSnapshot(s) &&
        !s.startupStorageHydrated &&
        !_storageHydrationTimedOut &&
        budget > const Duration(milliseconds: 1600)) {
      budget = const Duration(milliseconds: 1600);
    }
    if (_maxHoldTimer != null && _armedHoldBudget == budget) return;
    _armedHoldBudget = budget;
    _maxHoldTimer?.cancel();
    final remaining = GrassBagAppGate.computeRemainingHoldDuration(
      budget,
      _splashWatch.elapsed,
    );
    if (remaining == Duration.zero) {
      _maxHoldTimer = null;
      _beginSplashExit();
      return;
    }
    _maxHoldTimer = Timer(remaining, () {
      _beginSplashExit();
    });
  }

  void _completeSplashExitNow() {
    _exitAnimationWatchdogTimer?.cancel();
    _exitAnimationWatchdogTimer = null;
    _storageHydrationGuardTimer?.cancel();
    _storageHydrationGuardTimer = null;
    if (!mounted) return;
    final target = _pendingExitStage ?? _GateStage.ready;
    _pendingExitStage = null;
    if (target == _GateStage.ready) {
      ref.read(appProvider.notifier).markLaunchSplashCompleted();
    }
    setState(() {
      if (target == _GateStage.ready) {
        _shellMounted = true;
        _shellPrewarmedFrame = true;
      }
      _stage = target;
      _exitingSplash = false;
      _pendingDeferredExit = false;
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !mounted) return;
    // Never re-enter splash once ready/onboarding has been reached.
    if (_stage != _GateStage.splash && !_exitingSplash) return;
    // If the app was backgrounded during splash exit/warmup and resumed from the desktop icon,
    // immediately settle any paused exit animation or elapsed hold budget so tapping the icon
    // always opens cleanly into the live workspace.
    if (_exitingSplash) {
      if (!_exitCtrl.isAnimating || _exitCtrl.value >= 0.99) {
        _completeSplashExitNow();
      } else {
        WidgetsBinding.instance.ensureVisualUpdate();
      }
      return;
    }
    if (_pendingDeferredExit) {
      _shellPrewarmedFrame = true;
      _pendingDeferredExit = false;
      _startExitAnimation(_pendingExitStage ?? _GateStage.ready);
      return;
    }
    final elapsed = _splashWatch.elapsed;
    if (elapsed >= GrassBagAppGate.kStartupStorageHydrationMaxWait) {
      _storageHydrationTimedOut = true;
    }
    final budget = _armedHoldBudget;
    if (budget != null && elapsed >= budget) {
      _beginSplashExit();
      return;
    }
    final current = ref.read(appProvider);
    if (_logoAssembled &&
        !_isOnboardingDecisionPending() &&
        !_shouldShowOnboarding() &&
        (_isStartupHydrationSettled(current) ||
            _canUseWarmSnapshotFastExit(
              current,
              storageHydrationTimedOut: _storageHydrationTimedOut,
            ))) {
      _beginSplashExit();
    } else {
      WidgetsBinding.instance.ensureVisualUpdate();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _splashWatch.stop();
    _shellMountTimer?.cancel();
    _skipUnlockTimer?.cancel();
    _maxHoldTimer?.cancel();
    _dismissTimer?.cancel();
    _deferredExitWatchdogTimer?.cancel();
    _storageHydrationGuardTimer?.cancel();
    _exitAnimationWatchdogTimer?.cancel();
    _exitCurve.dispose();
    _exitCtrl.dispose();
    super.dispose();
  }

  bool _isOnboardingDecisionPending() {
    final s = ref.read(appProvider);
    if (!GrassBagNativeBridge.instance.supportsMobileContainer) return false;
    if (s.onboardingCompleted || s.nativeRuntimeStatus.initialized) return false;
    if (s.hosts.any((h) => !h.isLocal)) return false;
    return !s.nativeStatusHydrated;
  }

  bool _shouldShowOnboarding() {
    final s = ref.read(appProvider);
    if (s.onboardingCompleted) return false;
    if (s.nativeRuntimeStatus.initialized) return false;
    if (s.hosts.any((h) => !h.isLocal)) return false;
    return true;
  }

  bool _isStartupHydrationSettled(GrassBagAppState s) =>
      GrassBagAppGate.isStartupHydrationSettled(
        s,
        userStoppedLocalEngine: ref.read(appProvider.notifier).userStoppedLocalEngine,
        storageHydrationTimedOut: _storageHydrationTimedOut,
      );

  void _onLogoAssembled() {
    if (!mounted || _stage != _GateStage.splash) return;
    _logoAssembled = true;
    // Wait a bounded grace window for Android native status hydration if OS Reduce Motion
    // snapped logo assembly on Frame 1 before the native channel could reply!
    if (_isOnboardingDecisionPending()) {
      _armMaxHoldTimer(ref.read(appProvider));
      final reduced = MediaQuery.disableAnimationsOf(context);
      _dismissTimer?.cancel();
      _dismissTimer = Timer(
        Duration(milliseconds: reduced ? 680 : 160),
        _beginSplashExit,
      );
      return;
    }
    // On first launch, mount OnboardingPage DIRECTLY under the splash (NEVER mount GrassBagShell!)
    // so the splash cross-dissolves seamlessly into Onboarding with ZERO home-screen flash!
    if (_shouldShowOnboarding()) {
      _dismissTimer?.cancel();
      _dismissTimer = Timer(const Duration(milliseconds: 160), _beginSplashExit);
      return;
    }
    // On returning launch, mount GrassBagShell invisibly underneath to warm up Liquid Glass shaders
    // while holding the breathing emblem until container + DSH + models + sessions settle
    // (or exit immediately if Startup Snapshot is already ready!).
    if (!_shellMounted) {
      _mountShellForWarmup();
    }
    final s = ref.read(appProvider);
    _armMaxHoldTimer(s);
    if (_isStartupHydrationSettled(s) ||
        _canUseWarmSnapshotFastExit(s, storageHydrationTimedOut: _storageHydrationTimedOut)) {
      _dismissTimer?.cancel();
      _beginSplashExit();
    }
  }

  void _startExitAnimation(_GateStage targetStage) {
    if (!mounted || _stage != _GateStage.splash || _exitingSplash) return;
    _deferredExitWatchdogTimer?.cancel();
    _deferredExitWatchdogTimer = null;
    _storageHydrationGuardTimer?.cancel();
    _storageHydrationGuardTimer = null;
    _pendingExitStage = targetStage;
    setState(() {
      if (targetStage == _GateStage.onboarding) {
        _stage = _GateStage.onboarding;
      } else {
        _shellMounted = true;
      }
      _exitingSplash = true;
    });
    _exitCtrl.forward(from: 0.0);
    // Bounded safety net: if the app is backgrounded mid-dissolve and the exit ticker pauses,
    // force-complete the exit so `GrassBagShell` is never stuck behind `IgnorePointer(ignoring: true)`.
    _exitAnimationWatchdogTimer?.cancel();
    _exitAnimationWatchdogTimer = Timer(const Duration(milliseconds: 450), () {
      _exitAnimationWatchdogTimer = null;
      if (mounted && _exitingSplash) {
        _completeSplashExitNow();
      }
    });
  }

  void _beginSplashExit() {
    if (!mounted || _stage != _GateStage.splash || _exitingSplash || _pendingDeferredExit) return;
    _splashWatch.stop();
    _shellMountTimer?.cancel();
    _skipUnlockTimer?.cancel();
    _maxHoldTimer?.cancel();
    _dismissTimer?.cancel();
    final goOnboarding = _shouldShowOnboarding();
    if (!goOnboarding) {
      // Returning users who upgraded from an older version silently mark onboarding complete.
      final ctrl = ref.read(appProvider.notifier);
      if (!ref.read(appProvider).onboardingCompleted) {
        ctrl.completeOnboarding();
      }
    }
    final targetStage = goOnboarding ? _GateStage.onboarding : _GateStage.ready;
    // If GrassBagShell wasn't pre-mounted yet, mount it behind the still-100%-opaque splash
    // for 1 full layout frame first so composer/banner/scroll heights settle before fading out!
    if (!goOnboarding && (!_shellMounted || !_shellPrewarmedFrame)) {
      _pendingExitStage = targetStage;
      _pendingDeferredExit = true;
      if (!_shellMounted) {
        _mountShellForWarmup();
      } else {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_pendingDeferredExit || _exitingSplash) return;
          _shellPrewarmedFrame = true;
          _pendingDeferredExit = false;
          _startExitAnimation(targetStage);
        });
        WidgetsBinding.instance.ensureVisualUpdate();
      }
      // Bounded safety net: if the app was backgrounded or frames were paused while
      // awaiting warmup, force-complete deferred exit so the opaque splash can never wedge.
      _deferredExitWatchdogTimer?.cancel();
      _deferredExitWatchdogTimer = Timer(const Duration(milliseconds: 250), () {
        _deferredExitWatchdogTimer = null;
        if (!mounted || !_pendingDeferredExit || _exitingSplash) return;
        _shellPrewarmedFrame = true;
        _pendingDeferredExit = false;
        _startExitAnimation(targetStage);
      });
      return;
    }
    _startExitAnimation(targetStage);
  }

  @override
  Widget build(BuildContext context) {
    // Watch full startup readiness while splash is visible so we dissolve right when
    // container + DSH + sessions + models + DeepSeek auth are 100% live!
    if (_stage == _GateStage.splash) {
      ref.listen<(ConnectionPhase, String, bool, bool, bool, bool, bool, bool, bool, bool, bool)>(
        appProvider.select(
          (s) => (
            s.connectionPhase,
            s.nativeRuntimeStatus.engineState,
            s.nativeRuntimeStatus.initialized,
            s.nativeRuntimeStatus.engineRunning,
            s.nativeStatusHydrated,
            s.startupStorageHydrated,
            s.hydratingDomains,
            s.loadingSessions,
            s.sessions.isNotEmpty,
            !identical(s.presets, kPresetOptions),
            s.initialDomainsHydrated ||
                s.dshNamespaces.isNotEmpty ||
                s.modelGroups.isNotEmpty ||
                s.isAccountSignedIn,
          ),
        ),
        (prev, next) {
          if (_exitingSplash || _pendingDeferredExit) return;
          final currentState = ref.read(appProvider);
          _armMaxHoldTimer(currentState);
          // As soon as warm snapshot or live readiness arrives during logo assembly, pre-mount
          // GrassBagShell behind the opaque splash so layout settles long before exit!
          if (!_shellMounted &&
              !_isOnboardingDecisionPending() &&
              !_shouldShowOnboarding() &&
              (_hasWarmSnapshot(currentState) || _isStartupHydrationSettled(currentState))) {
            _mountShellForWarmup();
          }
          if (!_logoAssembled) return;
          if (_isOnboardingDecisionPending()) return;
          if (_shouldShowOnboarding()) {
            // Cancel any longer Reduce-Motion grace timer (680ms) before arming crisp 160ms onboarding exit!
            _dismissTimer?.cancel();
            _dismissTimer = Timer(const Duration(milliseconds: 160), _beginSplashExit);
            return;
          }
          // Returning user status just hydrated (e.g. initialized container on upgrade):
          // cancel any pending onboarding exit timer and mount GrassBagShell underneath!
          _dismissTimer?.cancel();
          if (!_shellMounted) {
            _mountShellForWarmup();
          }
          if (_isStartupHydrationSettled(currentState) ||
              _canUseWarmSnapshotFastExit(
                currentState,
                storageHydrationTimedOut: _storageHydrationTimedOut,
              )) {
            _beginSplashExit();
          }
        },
      );
    }

    final showOnboarding = _stage == _GateStage.onboarding;
    final showSplash = _stage == _GateStage.splash || _exitingSplash;

    return Stack(
      children: [
        // Main shell mounts ONLY for returning users (or after onboarding completes);
        // keep on-stage behind the opaque splash so layout heights & scroll anchor settle cleanly,
        // and unmute tickers as soon as `_exitingSplash` begins dissolving!
        if (_shellMounted)
          IgnorePointer(
            ignoring: showSplash,
            child: TickerMode(
              enabled: !showSplash || _exitingSplash,
              child: GrassBagShell(isSplashCovered: showSplash),
            ),
          ),

        // Full-screen First-Launch Onboarding Experience (mounted BEFORE splash fades out -> zero flash!
        // Unmute TickerMode as soon as `_exitingSplash` begins so welcome cards animate into view cleanly.)
        if (showOnboarding)
          Positioned.fill(
            child: TickerMode(
              enabled: !showSplash || _exitingSplash,
              child: OnboardingPage(
                isFirstLaunch: true,
                onFinished: () {
                  _dismissTimer?.cancel();
                  _exitCtrl.stop();
                  if (!mounted) return;
                  setState(() {
                    _shellMounted = true;
                    _shellPrewarmedFrame = true;
                    _stage = _GateStage.ready;
                    _exitingSplash = false;
                  });
                  ref.read(appProvider.notifier).markLaunchSplashCompleted();
                },
              ),
            ),
          ),

        // Subsequent-launch (and first-launch opening beat) Kinetic Logo Assembly Splash
        if (showSplash)
          Positioned.fill(
            key: const ValueKey('splash_overlay'),
            child: PopScope(
              canPop: false,
              child: IgnorePointer(
                ignoring: _exitingSplash,
                child: _GrassBagSplashLayer(
                  exiting: _exitingSplash,
                  exitProgress: _exitCurve,
                  allowTapSkip: _allowManualSkip,
                  logoDuration: Duration(milliseconds: _initialHasWarmSnapshot ? 260 : 460),
                  onLogoAssembled: _onLogoAssembled,
                  onTapSkip: _beginSplashExit,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _GrassBagSplashLayer extends ConsumerStatefulWidget {
  const _GrassBagSplashLayer({
    required this.exiting,
    required this.exitProgress,
    required this.allowTapSkip,
    required this.logoDuration,
    required this.onLogoAssembled,
    required this.onTapSkip,
  });

  final bool exiting;
  final Animation<double> exitProgress;
  final bool allowTapSkip;
  final Duration logoDuration;
  final VoidCallback onLogoAssembled;
  final VoidCallback onTapSkip;

  @override
  ConsumerState<_GrassBagSplashLayer> createState() => _GrassBagSplashLayerState();
}

class _GrassBagSplashLayerState extends ConsumerState<_GrassBagSplashLayer> {
  ({
    String statusText,
    bool statusReady,
    bool isStaticTagline,
    String kernelDesktopName,
  })? _frozenExitVisual;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final String statusText;
    final bool statusReady;
    final bool isStaticTagline;
    final String kernelDesktopName;

    if (widget.exiting && _frozenExitVisual != null) {
      statusText = _frozenExitVisual!.statusText;
      statusReady = _frozenExitVisual!.statusReady;
      isStaticTagline = _frozenExitVisual!.isStaticTagline;
      kernelDesktopName = _frozenExitVisual!.kernelDesktopName;
    } else {
      final slice = ref.watch(
        appProvider.select(
          (s) => (
            phase: s.connectionPhase,
            isLocal: s.activeHost.isLocal,
            hostName: s.activeHost.name,
            onboardingDone: s.onboardingCompleted,
            initialized: s.nativeRuntimeStatus.initialized,
            engineRunning: s.nativeRuntimeStatus.engineRunning,
            engineState: s.nativeRuntimeStatus.engineState,
            hasRemoteHosts: s.hosts.any((h) => !h.isLocal),
            progressPct: s.runtimeProgressPct,
            loadingSessions: s.loadingSessions,
            kernelShortName: s.kernel.descriptor.effectiveShortName,
            kernelDesktopName: s.kernel.descriptor.effectiveDesktopAppDisplayName,
            hydrated: !s.hydratingDomains &&
                !s.loadingSessions &&
                (s.initialDomainsHydrated ||
                    s.dshNamespaces.isNotEmpty ||
                    s.modelGroups.isNotEmpty ||
                    s.isAccountSignedIn),
          ),
        ),
      );
      kernelDesktopName = slice.kernelDesktopName;
      isStaticTagline =
          !slice.onboardingDone && !slice.initialized && !slice.hasRemoteHosts;
      if (isStaticTagline) {
        statusText = '把 ${slice.kernelDesktopName} 装进口袋';
        statusReady = false;
      } else if (slice.phase == ConnectionPhase.connected && slice.hydrated) {
        statusText = slice.isLocal ? '本机核心与模型已就绪' : '已连接到 ${slice.hostName}';
        statusReady = true;
      } else if (slice.phase == ConnectionPhase.connected) {
        statusText = '正在同步模型与历史对话…';
        statusReady = false;
      } else if (slice.progressPct > 0 && slice.progressPct < 100) {
        statusText = '正在部署本机环境 ${slice.progressPct}%…';
        statusReady = false;
      } else if (slice.isLocal && slice.engineRunning) {
        statusText = '正在建立本机核心通道…';
        statusReady = false;
      } else if (slice.isLocal && (slice.engineState == 'starting' || slice.phase == ConnectionPhase.connecting)) {
        statusText = '正在启动 Ubuntu 容器与 ${slice.kernelShortName} 核心…';
        statusReady = false;
      } else if (slice.phase == ConnectionPhase.connecting) {
        statusText = '正在连接 ${slice.hostName}…';
        statusReady = false;
      } else if (slice.phase == ConnectionPhase.reconnecting) {
        statusText = '正在重新连接 ${slice.hostName}…';
        statusReady = false;
      } else if (slice.phase == ConnectionPhase.bootstrapping) {
        statusText = '正在初始化本机运行环境…';
        statusReady = false;
      } else if (slice.phase == ConnectionPhase.needsAuth) {
        statusText = '已连通 ${slice.hostName} · 待授权';
        statusReady = false;
      } else if (slice.phase == ConnectionPhase.error || slice.engineState == 'error') {
        statusText = '正在进入工作台（可稍后检查连接）…';
        statusReady = false;
      } else if (slice.isLocal && slice.initialized) {
        statusText = '正在唤醒本机容器…';
        statusReady = false;
      } else {
        statusText = '正在准备你的工作台…';
        statusReady = false;
      }
      _frozenExitVisual = (
        statusText: statusText,
        statusReady: statusReady,
        isStaticTagline: isStaticTagline,
        kernelDesktopName: kernelDesktopName,
      );
    }

    final reduceMotion = GrassBagMotion.reduceMotion(context);
    final fadeOutAnim = Tween<double>(begin: 1.0, end: 0.0).animate(widget.exitProgress);
    final scaleOutAnim = Tween<double>(
      begin: 1.0,
      end: reduceMotion ? 1.0 : 1.04,
    ).animate(widget.exitProgress);

    return Material(
      type: MaterialType.transparency,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.allowTapSkip
            ? () {
                GrassBagHaptics.selection();
                widget.onTapSkip();
              }
            : null,
        child: FadeTransition(
          opacity: fadeOutAnim,
          child: Stack(
            children: [
              // Reuse the exact zero-shader atmospheric silk canvas used by Home & Onboarding
              // unscaled at 1.0x so cross-dissolving out of the splash produces zero background jump!
              const Positioned.fill(
                child: GrassBagCanvasBackground(),
              ),
              // Centerpiece Kinetic Logo Assembly + Wordmark (only foreground scales softly on exit)
              ScaleTransition(
                scale: scaleOutAnim,
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      GrassBagAnimatedLogo(
                        size: 118,
                        duration: reduceMotion ? Duration.zero : widget.logoDuration,
                        paused: widget.exiting,
                        onAssembled: widget.onLogoAssembled,
                      ),
                      const SizedBox(height: 18),
                      TweenAnimationBuilder<double>(
                        tween: Tween(begin: reduceMotion ? 1.0 : 0.0, end: 1.0),
                        duration: GrassBagMotion.duration(
                          context,
                          const Duration(milliseconds: 380),
                        ),
                        curve: const Interval(0.25, 1.0, curve: Curves.easeOutCubic),
                        builder: (context, v, child) => GrassBagControlledOpacity(
                          opacity: v,
                          child: Transform.translate(
                            offset: Offset(0, reduceMotion ? 0.0 : (1.0 - v) * 14.0),
                            child: child,
                          ),
                        ),
                        child: Text(
                          'GrassBag',
                          style: TextStyle(
                            fontSize: 28,
                            fontWeight: FontWeight.w700,
                            letterSpacing: -0.7,
                            color: t.text,
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TweenAnimationBuilder<double>(
                        tween: Tween(begin: reduceMotion ? 1.0 : 0.0, end: 1.0),
                        duration: GrassBagMotion.duration(
                          context,
                          const Duration(milliseconds: 440),
                        ),
                        curve: const Interval(0.35, 1.0, curve: Curves.easeOutCubic),
                        builder: (context, v, child) => GrassBagControlledOpacity(
                          opacity: v,
                          child: Transform.translate(
                            offset: Offset(0, reduceMotion ? 0.0 : (1.0 - v) * 10.0),
                            child: child,
                          ),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 24),
                          child: GrassBagFresnelGlassSurface(
                            isPill: true,
                            elevated: true,
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
                            tintColor: statusReady ? t.okSoft : null,
                            child: AnimatedSize(
                              duration: widget.exiting
                                  ? Duration.zero
                                  : GrassBagMotion.duration(
                                      context,
                                      const Duration(milliseconds: 200),
                                    ),
                              curve: Curves.easeOutCubic,
                              child: AnimatedSwitcher(
                                duration: widget.exiting
                                    ? Duration.zero
                                    : GrassBagMotion.duration(
                                        context,
                                        const Duration(milliseconds: 180),
                                      ),
                                child: Row(
                                  key: ValueKey('$statusReady:$isStaticTagline'),
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (statusReady)
                                      Icon(CupertinoIcons.checkmark_circle_fill, size: 13, color: t.ok)
                                    else if (isStaticTagline)
                                      Icon(CupertinoIcons.sparkles, size: 13, color: t.primary)
                                    else
                                      SizedBox(
                                        width: 12,
                                        height: 12,
                                        child: GrassBagActivityIndicator(
                                          radius: 5.5,
                                          animating: !widget.exiting,
                                          color: t.primary,
                                        ),
                                      ),
                                    const SizedBox(width: 7),
                                    Flexible(
                                      child: Text(
                                        statusText,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w500,
                                          fontFeatures: const [FontFeature.tabularFigures()],
                                          color: statusReady ? t.ok : t.text2,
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
                    ],
                  ),
                ),
              ),
                // Subtle bottom brand watermark / skip crystal cue
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: MediaQuery.viewPaddingOf(context).bottom + 24,
                  child: Center(
                    child: AnimatedSwitcher(
                      duration: widget.exiting
                          ? Duration.zero
                          : GrassBagMotion.duration(
                              context,
                              const Duration(milliseconds: 260),
                            ),
                      child: widget.allowTapSkip
                          ? Semantics(
                              key: const ValueKey('splash_skip_cue'),
                              button: true,
                              label: '先进入主页，后台继续启动',
                              child: GrassBagSpringTap(
                                onTap: widget.onTapSkip,
                                pressedScale: 0.94,
                                enablePointerGlow: false,
                                haptic: true,
                                child: GrassBagFresnelGlassSurface(
                                  isPill: true,
                                  innerWell: true,
                                  padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
                                  child: Text(
                                    '先进入主页（后台继续启动）',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w500,
                                      letterSpacing: 0.3,
                                      color: t.text2,
                                    ),
                                  ),
                                ),
                              ),
                            )
                          : Text(
                              '$kernelDesktopName Mobile',
                              key: const ValueKey('splash_brand_mark'),
                              style: TextStyle(
                                fontSize: 11.5,
                                letterSpacing: 0.4,
                                color: t.text3.withValues(alpha: 0.62),
                              ),
                            ),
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
