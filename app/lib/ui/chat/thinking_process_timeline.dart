import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';

/// Optical hairline vertical rail (`1.1px`) for the frameless thinking & step timeline.
///
/// Uses a gentle top/bottom vertical fade in standard modes so the rail feels like an
/// optical silk thread directly on the conversation canvas, while switching to a firm
/// uniform hairline in `highContrast` accessibility mode.
class ThinkingTimelineRailPainter extends CustomPainter {
  const ThinkingTimelineRailPainter({
    required this.color,
    this.axisX = 8.0,
    this.strokeWidth = 1.1,
    this.fadeEnds = true,
  });

  final Color color;
  final double axisX;
  final double strokeWidth;
  final bool fadeEnds;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.height <= 8) return;
    final topY = 3.0;
    final bottomY = math.max(topY + 2.0, size.height - 4.0);
    final paint = Paint()
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;

    if (fadeEnds && (bottomY - topY) > 28) {
      final fadeSpan = math.min(14.0, (bottomY - topY) * 0.16);
      final topStop = (fadeSpan / (bottomY - topY)).clamp(0.02, 0.25);
      final bottomStop = (1.0 - topStop).clamp(0.75, 0.98);
      paint.shader = LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        stops: [0.0, topStop, bottomStop, 1.0],
        colors: [
          color.withValues(alpha: 0.0),
          color,
          color,
          color.withValues(alpha: 0.0),
        ],
      ).createShader(Rect.fromLTWH(axisX - 1, topY, 2, bottomY - topY));
    } else {
      paint.color = color;
    }

    canvas.drawLine(Offset(axisX, topY), Offset(axisX, bottomY), paint);
  }

  @override
  bool shouldRepaint(covariant ThinkingTimelineRailPainter oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.axisX != axisX ||
      oldDelegate.strokeWidth != strokeWidth ||
      oldDelegate.fadeEnds != fadeEnds;
}

/// Resolves the calibrated optical hairline color for the thinking timeline across
/// light/dark modes, 3 glass tiers (`liquid` / `frosted` / `solid`), and `highContrast`.
Color resolveThinkingTimelineRailColor(
  BuildContext context,
  GrassBagTokens t, {
  bool nested = false,
}) {
  final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
  final tier = resolveAmbientGlassTier(context);
  final isSolid = tier == GrassBagGlassTier.solid;
  if (highContrast) {
    return t.text.withValues(alpha: nested ? 0.26 : 0.34);
  }
  if (isSolid) {
    return t.isDark
        ? Colors.white.withValues(alpha: nested ? 0.11 : 0.15)
        : t.sepStrong.withValues(alpha: nested ? 0.45 : 0.62);
  }
  return t.isDark
      ? Colors.white.withValues(alpha: nested ? 0.095 : 0.125)
      : t.text.withValues(alpha: nested ? 0.09 : 0.115);
}

/// Resolves the borderless tonal recess decoration used ONLY when a lightweight tool step
/// is tapped open to reveal its arguments / diff / output. Zero hard outline in `liquid`
/// and `frosted` tiers; crisp accessible hairline in `highContrast` and `solid`.
ShapeDecoration buildThinkingDetailWellDecoration({
  required BuildContext context,
  required GrassBagTokens t,
  required bool isError,
  double borderRadius = 11.0,
}) {
  final tier = resolveAmbientGlassTier(context);
  final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
  final isSolid = tier == GrassBagGlassTier.solid;

  final Color fill;
  if (isError) {
    fill = t.err.withValues(alpha: t.isDark ? 0.075 : 0.045);
  } else if (isSolid || highContrast) {
    fill = t.isDark
        ? Color.lerp(t.cardSolid, Colors.white, 0.025)!
        : t.fill1.withValues(alpha: 0.72);
  } else if (t.isDark) {
    fill = Colors.white.withValues(alpha: tier == GrassBagGlassTier.frosted ? 0.052 : 0.036);
  } else {
    fill = t.text.withValues(alpha: tier == GrassBagGlassTier.frosted ? 0.042 : 0.030);
  }

  final BorderSide side;
  if (highContrast) {
    side = BorderSide(
      color: isError
          ? t.err.withValues(alpha: 0.55)
          : t.text.withValues(alpha: t.isDark ? 0.38 : 0.28),
      width: 0.85,
    );
  } else if (isSolid) {
    side = BorderSide(
      color: isError ? t.err.withValues(alpha: 0.28) : t.sep.withValues(alpha: 0.75),
      width: 0.55,
    );
  } else {
    side = BorderSide.none;
  }

  return ShapeDecoration(
    color: fill,
    shape: RoundedSuperellipseBorder(
      borderRadius: BorderRadius.circular(borderRadius),
      side: side,
    ),
  );
}

/// Minimal semantic node dot mounted on the frameless timeline for lightweight tool steps.
/// Preserves the `tool-rail-<callId>` key contract with a clean zero-shadow `BoxDecoration`.
class ThinkingTimelineNodeDot extends StatelessWidget {
  const ThinkingTimelineNodeDot({
    super.key,
    required this.railKey,
    required this.color,
    this.size = 5.5,
    this.ringColor,
  });

  final Key railKey;
  final Color color;
  final double size;
  final Color? ringColor;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 14,
      height: 14,
      child: Center(
        child: SizedBox(
          width: size,
          height: size,
          child: DecoratedBox(
            key: railKey,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              border: ringColor != null ? Border.all(color: ringColor!, width: 1.0) : null,
            ),
          ),
        ),
      ),
    );
  }
}

/// Whisper-quiet frameless inline action button (zero pill box, zero border) for
/// thinking timeline controls (`复制`, `全屏`, `引用`, `收起思考`, `收起思考与过程`).
class ThinkingFramelessAction extends StatelessWidget {
  const ThinkingFramelessAction({
    super.key,
    this.tapKey,
    required this.label,
    required this.color,
    required this.onTap,
    this.icon,
    this.iconWidget,
    this.fontSize = 11.2,
    this.fontWeight = FontWeight.w500,
    this.padding = const EdgeInsets.symmetric(horizontal: 5, vertical: 4),
    this.semanticsLabel,
  });

  final Key? tapKey;
  final String label;
  final Color color;
  final VoidCallback onTap;
  final IconData? icon;
  final Widget? iconWidget;
  final double fontSize;
  final FontWeight fontWeight;
  final EdgeInsetsGeometry padding;
  final String? semanticsLabel;

  @override
  Widget build(BuildContext context) {
    final child = GrassBagSpringTap(
      key: tapKey,
      onTap: onTap,
      pressedScale: 0.96,
      enablePointerGlow: false,
      haptic: true,
      child: Padding(
        padding: padding,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (iconWidget != null) ...[
              iconWidget!,
              const SizedBox(width: 3.5),
            ] else if (icon != null) ...[
              Icon(icon, size: fontSize + 0.3, color: color),
              const SizedBox(width: 3.5),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: fontSize,
                fontWeight: fontWeight,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
    if (semanticsLabel != null) {
      return Semantics(button: true, label: semanticsLabel, child: child);
    }
    return child;
  }
}

/// Parses compact diff summaries like `+18 -6`, `+12`, or `-4` into frameless
/// inline semantic monospace tokens (`+18` in muted green, `-6` in muted red).
class ThinkingDiffDeltaText extends StatelessWidget {
  const ThinkingDiffDeltaText({
    super.key,
    required this.summary,
    required this.tokens,
  });

  final String summary;
  final GrassBagTokens tokens;

  static final RegExp _diffDeltaRe = RegExp(r'^(\+\d+)?\s*(-\d+)?$');

  static bool matches(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return false;
    final m = _diffDeltaRe.firstMatch(trimmed);
    return m != null && (m.group(1) != null || m.group(2) != null);
  }

  @override
  Widget build(BuildContext context) {
    final m = _diffDeltaRe.firstMatch(summary.trim());
    if (m == null) return const SizedBox.shrink();
    final added = m.group(1);
    final removed = m.group(2);
    final okColor = tokens.isDark
        ? const Color(0xFF4ADE80).withValues(alpha: 0.88)
        : tokens.ok.withValues(alpha: 0.88);
    final errColor = tokens.isDark
        ? const Color(0xFFF87171).withValues(alpha: 0.88)
        : tokens.err.withValues(alpha: 0.86);
    const baseStyle = TextStyle(
      fontFamily: 'monospace',
      fontSize: 10.6,
      fontWeight: FontWeight.w600,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (added != null) Text(added, style: baseStyle.copyWith(color: okColor)),
        if (added != null && removed != null) const SizedBox(width: 4),
        if (removed != null) Text(removed, style: baseStyle.copyWith(color: errColor)),
      ],
    );
  }
}
