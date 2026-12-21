import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:gbridge_client/gbridge_client.dart';

import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';

/// Calibrated 4-level optical ink hierarchy for the thinking & execution timeline:
/// - Level 1 (100%): Final assistant prose (owned by `_AssistantBody`)
/// - Level 2 (~78-84%): Primary step targets, filenames, expanded process header
/// - Level 3 (~62-68%): Thought / reasoning prose & action verbs
/// - Level 4 (~42-46%): Timestamps, line counts, quiet icons & chevrons
@immutable
class ThinkingInkPalette {
  const ThinkingInkPalette({
    required this.primaryAction,
    required this.thoughtProse,
    required this.metaQuiet,
    required this.previewProse,
    required this.iconQuiet,
    required this.chevronQuiet,
    required this.accent,
    required this.diffAdd,
    required this.diffRemove,
    required this.railColor,
    required this.highContrast,
  });

  final Color primaryAction;
  final Color thoughtProse;
  final Color metaQuiet;
  final Color previewProse;
  final Color iconQuiet;
  final Color chevronQuiet;
  final Color accent;
  final Color diffAdd;
  final Color diffRemove;
  final Color railColor;
  final bool highContrast;

  static ThinkingInkPalette resolve(BuildContext context, GrassBagTokens t) {
    final hc = MediaQuery.maybeHighContrastOf(context) ?? false;
    final tier = resolveAmbientGlassTier(context);
    final isSolid = tier == GrassBagGlassTier.solid;
    final dark = t.isDark;

    final railColor = hc
        ? t.text.withValues(alpha: dark ? 0.36 : 0.34)
        : isSolid
            ? (dark
                ? Colors.white.withValues(alpha: 0.14)
                : t.sepStrong.withValues(alpha: 0.56))
            : (dark
                ? Colors.white.withValues(alpha: 0.12)
                : t.text.withValues(alpha: 0.105));

    return ThinkingInkPalette(
      primaryAction: t.text.withValues(alpha: hc ? 0.96 : (dark ? 0.84 : 0.80)),
      thoughtProse: t.text.withValues(alpha: hc ? 0.84 : (dark ? 0.68 : 0.64)),
      metaQuiet: t.text.withValues(alpha: hc ? 0.68 : (dark ? 0.44 : 0.42)),
      previewProse: t.text.withValues(alpha: hc ? 0.72 : (dark ? 0.50 : 0.48)),
      iconQuiet: t.text.withValues(alpha: hc ? 0.74 : (dark ? 0.48 : 0.46)),
      chevronQuiet: t.text.withValues(alpha: hc ? 0.72 : (dark ? 0.40 : 0.38)),
      accent: dark ? t.primaryHi : t.primary,
      diffAdd: dark
          ? const Color(0xFF34D399).withValues(alpha: 0.92)
          : const Color(0xFF0E8A56).withValues(alpha: 0.92),
      diffRemove: dark
          ? const Color(0xFFF87171).withValues(alpha: 0.90)
          : const Color(0xFFD1433F).withValues(alpha: 0.90),
      railColor: railColor,
      highContrast: hc,
    );
  }
}

/// Ultra-delicate `1.0px` vertical optical hairline rail with smooth top/bottom
/// vertical alpha fade (`fadeTop` / `fadeBottom`), aligned cleanly to `axisX`.
class ThinkingTimelineRailPainter extends CustomPainter {
  const ThinkingTimelineRailPainter({
    required this.color,
    this.axisX = 7.0,
    this.strokeWidth = 1.0,
    this.fadeEnds = true,
    this.fadeBottomOnly = false,
  });

  final Color color;
  final double axisX;
  final double strokeWidth;
  final bool fadeEnds;
  final bool fadeBottomOnly;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.height <= 6) return;
    final topY = fadeBottomOnly ? 1.0 : 2.0;
    final bottomY = math.max(topY + 2.0, size.height - 2.0);
    final span = bottomY - topY;
    final paint = Paint()
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;

    if (fadeEnds && span > 14) {
      if (fadeBottomOnly) {
        paint.shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          stops: const [0.0, 0.35, 1.0],
          colors: [
            color.withValues(alpha: color.a * 0.85),
            color,
            color.withValues(alpha: 0.0),
          ],
        ).createShader(Rect.fromLTWH(axisX - 1, topY, 2, span));
      } else {
        final fadePx = math.min(14.0, span * 0.18);
        final topStop = (fadePx / span).clamp(0.02, 0.25);
        final botStop = (1.0 - topStop).clamp(0.75, 0.98);
        paint.shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          stops: [0.0, topStop, botStop, 1.0],
          colors: [
            color.withValues(alpha: 0.0),
            color,
            color,
            color.withValues(alpha: 0.0),
          ],
        ).createShader(Rect.fromLTWH(axisX - 1, topY, 2, span));
      }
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
      oldDelegate.fadeEnds != fadeEnds ||
      oldDelegate.fadeBottomOnly != fadeBottomOnly;
}

/// Tactile concentric inset surface used when an individual lightweight tool step
/// is tapped open for inspection. Features a subtle `0.5px` top highlight sheen in
/// `liquid` / `frosted` tiers and crisp accessible borders in `solid` / `highContrast`.
class ThinkingDetailWellSurface extends StatelessWidget {
  const ThinkingDetailWellSurface({
    super.key,
    required this.tokens,
    required this.isError,
    required this.child,
    this.borderRadius = 11.0,
    this.padding = const EdgeInsets.fromLTRB(11, 8.5, 11, 6),
  });

  final GrassBagTokens tokens;
  final bool isError;
  final Widget child;
  final double borderRadius;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final t = tokens;
    final tier = resolveAmbientGlassTier(context);
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final isSolid = tier == GrassBagGlassTier.solid;
    final isFrosted = tier == GrassBagGlassTier.frosted;

    final Color fill;
    if (isError) {
      fill = t.err.withValues(alpha: t.isDark ? 0.08 : 0.048);
    } else if (isSolid || highContrast) {
      fill = t.isDark
          ? Color.lerp(t.cardSolid, Colors.white, 0.03)!
          : t.cardSolid;
    } else if (t.isDark) {
      fill = Colors.white.withValues(alpha: isFrosted ? 0.060 : 0.044);
    } else {
      fill = Colors.white.withValues(alpha: isFrosted ? 0.84 : 0.72);
    }

    final BorderSide side;
    if (highContrast) {
      side = BorderSide(
        color: isError
            ? t.err.withValues(alpha: 0.58)
            : t.text.withValues(alpha: t.isDark ? 0.40 : 0.30),
        width: 0.85,
      );
    } else if (isSolid) {
      side = BorderSide(
        color: isError ? t.err.withValues(alpha: 0.30) : t.sep,
        width: 0.55,
      );
    } else {
      side = BorderSide(
        color: isError
            ? t.err.withValues(alpha: t.isDark ? 0.24 : 0.16)
            : (t.isDark
                ? Colors.white.withValues(alpha: 0.068)
                : t.text.withValues(alpha: 0.072)),
        width: 0.5,
      );
    }

    final inner = Container(
      padding: padding,
      decoration: ShapeDecoration(
        color: fill,
        shadows: (isSolid || highContrast || t.isDark)
            ? null
            : [
                BoxShadow(
                  color: t.text.withValues(alpha: 0.032),
                  blurRadius: 8,
                  offset: const Offset(0, 2),
                ),
              ],
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(borderRadius),
          side: side,
        ),
      ),
      child: child,
    );

    if (isSolid || highContrast) {
      return inner;
    }

    return CustomPaint(
      foregroundPainter: _TopHairlineSheenPainter(
        borderRadius: borderRadius,
        color: isError
            ? t.err.withValues(alpha: t.isDark ? 0.20 : 0.14)
            : (t.isDark
                ? Colors.white.withValues(alpha: 0.13)
                : Colors.white.withValues(alpha: 0.88)),
      ),
      child: inner,
    );
  }
}

class _TopHairlineSheenPainter extends CustomPainter {
  const _TopHairlineSheenPainter({
    required this.borderRadius,
    required this.color,
  });

  final double borderRadius;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= borderRadius * 2) return;
    final inset = math.max(8.0, borderRadius * 0.75);
    final rect = Rect.fromLTWH(inset, 0.25, size.width - inset * 2, 0.55);
    final paint = Paint()
      ..strokeWidth = 0.55
      ..shader = LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
        stops: const [0.0, 0.2, 0.8, 1.0],
        colors: [
          color.withValues(alpha: 0.0),
          color,
          color,
          color.withValues(alpha: 0.0),
        ],
      ).createShader(rect);
    canvas.drawLine(
      Offset(inset, 0.5),
      Offset(size.width - inset, 0.5),
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant _TopHairlineSheenPainter oldDelegate) =>
      oldDelegate.borderRadius != borderRadius || oldDelegate.color != color;
}

/// Crisp `13px` bespoke semantic line icon node for lightweight tool steps.
/// Keeps the `tool-rail-<callId>` key contract with a zero-shadow `BoxDecoration`.
class ThinkingStepIconNode extends StatelessWidget {
  const ThinkingStepIconNode({
    super.key,
    required this.railKey,
    required this.icon,
    required this.color,
    this.size = 12.8,
  });

  final Key railKey;
  final IconData icon;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 14,
      height: 16,
      child: DecoratedBox(
        key: railKey,
        decoration: const BoxDecoration(color: Colors.transparent),
        child: Center(
          child: Icon(icon, size: size, color: color),
        ),
      ),
    );
  }
}

/// Parses compact diff summaries like `+18 -6`, `+12`, or `-4` into frameless
/// inline semantic monospace tokens (`+18` emerald, `-6` coral).
class ThinkingDiffDeltaText extends StatelessWidget {
  const ThinkingDiffDeltaText({
    super.key,
    required this.summary,
    required this.palette,
  });

  final String summary;
  final ThinkingInkPalette palette;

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
    const baseStyle = TextStyle(
      fontFamily: 'monospace',
      fontSize: 10.6,
      fontWeight: FontWeight.w600,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (added != null) Text(added, style: baseStyle.copyWith(color: palette.diffAdd)),
        if (added != null && removed != null) const SizedBox(width: 4),
        if (removed != null) Text(removed, style: baseStyle.copyWith(color: palette.diffRemove)),
      ],
    );
  }
}

/// Formats compact step metadata for single-line micro-index rows:
/// e.g. `240 lines` -> `240L`, `12 处引用` -> `12 处`, `L4566-4620` -> `L4566`.
String formatCompactStepMeta(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final linesMatch = RegExp(r'^(\d+)\s*lines?$', caseSensitive: false).firstMatch(trimmed);
  if (linesMatch != null) return '${linesMatch.group(1)}L';
  final matchesMatch = RegExp(r'^(\d+)\s*matches?$', caseSensitive: false).firstMatch(trimmed);
  if (matchesMatch != null) return '${matchesMatch.group(1)} 处';
  final refMatch = RegExp(r'^(\d+)\s*处引用$').firstMatch(trimmed);
  if (refMatch != null) return '${refMatch.group(1)} 处';
  final rangeMatch = RegExp(r'^(L\d+)-\d+$').firstMatch(trimmed);
  if (rangeMatch != null) return rangeMatch.group(1)!;
  return trimmed.length > 14 ? '${trimmed.substring(0, 13)}…' : trimmed;
}

/// Extracts a crisp basename or compact symbol for micro-index rows so long
/// workspace paths like `app/lib/ui/chat/turn_process_widget.dart` display as
/// `turn_process_widget.dart` without ugly ellipsis truncation.
String compactTimelineFileTarget(String rawPath) {
  final trimmed = rawPath.trim();
  if (trimmed.isEmpty || !trimmed.contains('/')) return trimmed;
  if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.host.isNotEmpty) {
      final segs = uri.pathSegments.where((s) => s.isNotEmpty).toList();
      return segs.isEmpty ? uri.host : '${uri.host}/${segs.last}';
    }
    return trimmed;
  }
  final segs = trimmed.split('/').where((s) => s.isNotEmpty).toList();
  if (segs.isEmpty) return trimmed;
  return segs.last;
}

/// Builds a concise 1–2 line PC-style micro-preview for the collapsed thinking state.
/// Returns `null` if no meaningful preview exists.
({String text, bool isError})? buildCollapsedProcessPreview(
  List<NormalizedStep> steps, {
  required String Function(ToolStep step) displayTitleFor,
  required String Function(String name) verbFor,
}) {
  // 1. Prioritize error summary if a tool failed so issues are immediately visible.
  for (final s in steps.reversed) {
    if (s is ToolStep && s.status == 'error') {
      final target = compactTimelineFileTarget(displayTitleFor(s));
      final detail = s.summary.trim().replaceAll(RegExp(r'\s+'), ' ');
      final line = detail.isNotEmpty && !detail.startsWith('{')
          ? '${verbFor(s.name)} $target · $detail'
          : '${verbFor(s.name)} $target 执行失败';
      return (text: line, isError: true);
    }
  }

  // 2. Clean leading reasoning thought excerpt (strip markdown syntax & collapse whitespace).
  final reasoningChunks = <String>[];
  for (final s in steps) {
    if (s is ReasoningStep && !s.isIntermediateProse) {
      final src = s.text.trim().isNotEmpty ? s.text.trim() : s.collapsedPreview.trim();
      if (src.isNotEmpty) reasoningChunks.add(src);
    }
  }
  if (reasoningChunks.isNotEmpty) {
    var cleaned = reasoningChunks.first
        .replaceAll(RegExp(r'^#{1,4}\s+', multiLine: true), '')
        .replaceAll(RegExp(r'^[\s]*[-*•]\s+', multiLine: true), '')
        .replaceAll('**', '')
        .replaceAll('`', '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.length < 44) {
      // Enrich short thought excerpts with the key touched target so collapsed preview
      // communicates both reasoning and action at a glance (like Cursor / Claude Desktop).
      final toolSteps = steps.whereType<ToolStep>().toList();
      if (toolSteps.isNotEmpty) {
        final highlight = toolSteps.firstWhere(
          (st) {
            final low = st.name.toLowerCase();
            return low.contains('edit') || low.contains('write') || low.contains('bash');
          },
          orElse: () => toolSteps.first,
        );
        final target = compactTimelineFileTarget(displayTitleFor(highlight));
        final verb = verbFor(highlight.name);
        if (target.isNotEmpty && target != verb) {
          final suffix = toolSteps.length > 1
              ? '$verb $target 等 ${toolSteps.length} 步'
              : '$verb $target';
          final base = cleaned.replaceFirst(RegExp(r'[。．.!！；;]+$'), '').trimRight();
          cleaned = base.isNotEmpty ? '$base · $suffix' : suffix;
        }
      }
    }
    if (cleaned.length > 140) {
      cleaned = '${cleaned.substring(0, 139)}…';
    }
    if (cleaned.isNotEmpty) {
      return (text: cleaned, isError: false);
    }
  }

  // 3. Tool-only turns: build a sleek compact digest of key files / commands touched.
  final items = <String>[];
  for (final s in steps) {
    if (s is ToolStep) {
      final verb = verbFor(s.name);
      final target = compactTimelineFileTarget(displayTitleFor(s));
      final item = target.isNotEmpty && target != verb ? '$verb $target' : verb;
      if (!items.contains(item)) {
        items.add(item);
        if (items.length >= 3) break;
      }
    }
  }
  if (items.isNotEmpty) {
    return (text: items.join(' · '), isError: false);
  }
  return null;
}

/// Whisper-quiet frameless inline action (zero pill box, zero border).
class ThinkingFramelessAction extends StatelessWidget {
  const ThinkingFramelessAction({
    super.key,
    this.tapKey,
    required this.label,
    required this.color,
    required this.onTap,
    this.icon,
    this.iconWidget,
    this.fontSize = 11.0,
    this.fontWeight = FontWeight.w500,
    this.padding = const EdgeInsets.symmetric(horizontal: 4, vertical: 3.5),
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
              if (label.isNotEmpty) const SizedBox(width: 3.5),
            ] else if (icon != null) ...[
              Icon(icon, size: fontSize + 0.5, color: color),
              if (label.isNotEmpty) const SizedBox(width: 3.5),
            ],
            if (label.isNotEmpty)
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
