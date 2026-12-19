import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../services/native_bridge.dart';
import '../theme/grassbag_glass.dart';
import '../theme/grassbag_ios27_primitives.dart';
import '../theme/grassbag_theme.dart';
import '../ui/common/grassbag_sheets.dart';
import 'mini_app_registry.dart';
import 'mini_app_theme.dart';
import 'scripting_navigation_shell.dart';

/// Returns `true` if [rawUrl] is a syntactically valid `http` or `https` URL
/// targeting a public host (blocking loopback, RFC1918 private, CGNAT,
/// link-local/metadata, multicast, ULA, and embedded-credential URLs).
///
/// Reuses [MiniAppEntrypointRegistry.isPrivateOrLoopbackHost] as the single
/// SSRF guard across Scripting renderer images, map tiles, video streams,
/// video posters, media cards, and avatars.
bool isSafeScriptingNetworkUrl(String? rawUrl) {
  if (rawUrl == null) return false;
  final trimmed = rawUrl.trim();
  if (trimmed.isEmpty) return false;
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme) return false;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return false;
  if (uri.host.trim().isEmpty) return false;
  if (uri.userInfo.isNotEmpty) return false;
  if (MiniAppEntrypointRegistry.isPrivateOrLoopbackHost(uri.host)) {
    return false;
  }
  return true;
}

/// Signals that descendant controls are already placed inside an iOS grouped section/card
/// container so rows (`GbDisclosureGroup`, `GbPickerControl`, etc.) omit redundant nested
/// card chrome and align cleanly with native iOS Settings row geometry.
class GbGroupedCardScope extends InheritedWidget {
  const GbGroupedCardScope({
    super.key,
    this.insideGroupedCard = true,
    required super.child,
  });

  final bool insideGroupedCard;

  static bool isInside(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<GbGroupedCardScope>()?.insideGroupedCard ==
        true;
  }

  @override
  bool updateShouldNotify(covariant GbGroupedCardScope oldWidget) =>
      oldWidget.insideGroupedCard != insideGroupedCard;
}

// ---------------------------------------------------------------------------
// 1. Apple HIG Stepper (`- / +` segmented capsule with hold-to-repeat)
// ---------------------------------------------------------------------------

class GbAppleHigStepper extends StatelessWidget {
  const GbAppleHigStepper({
    super.key,
    required this.value,
    this.min = 0,
    this.max = 100,
    this.step = 1,
    this.label,
    this.unit = '',
    required this.onChanged,
  });

  final num value;
  final num min;
  final num max;
  final num step;
  final String? label;
  final String unit;
  final ValueChanged<num>? onChanged;

  String _formatNum(num v) {
    if (v is int || v == v.roundToDouble()) return '${v.round()}$unit';
    return '${v.toStringAsFixed(1)}$unit';
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final enabled = onChanged != null;
    final canDec = enabled && value - step >= min - 1e-9;
    final canInc = enabled && value + step <= max + 1e-9;

    final floatingTier = style.highContrast || style.reduceTransparency
        ? GrassBagGlassTier.solid
        : (style.miniTheme?.floatingGlassTier ?? style.glassTier);
    final useGlass = floatingTier != GrassBagGlassTier.solid &&
        style.surfaceStyle != MiniAppSurfaceStyle.outlined;

    Widget buildControl() {
      final row = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _StepperHalfButton(
            icon: CupertinoIcons.minus,
            enabled: canDec,
            onStep: () {
              final next = (value - step).clamp(min, max);
              onChanged?.call(step is int && value is int ? next.round() : next);
            },
          ),
          Container(
            width: 0.5,
            height: 18,
            color: style.borderStrong.withValues(alpha: 0.55),
          ),
          _StepperHalfButton(
            icon: CupertinoIcons.plus,
            enabled: canInc,
            onStep: () {
              final next = (value + step).clamp(min, max);
              onChanged?.call(step is int && value is int ? next.round() : next);
            },
          ),
        ],
      );
      if (useGlass) {
        return GrassBagGlass(
          tier: floatingTier,
          borderRadius: 999.0,
          height: 32.0,
          clearGlass: false,
          interactiveGlow: true,
          clipBehavior: Clip.antiAlias,
          child: row,
        );
      }
      return Container(
        height: 32,
        decoration: ShapeDecoration(
          color: style.miniTheme != null
              ? style.surfaceSecondary
              : (style.isDark
                  ? const Color(0x3D767680)
                  : const Color(0x1F767680)),
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(style.scaleRadius(9)),
            side: style.surfaceStyle == MiniAppSurfaceStyle.outlined
                ? BorderSide(color: style.border, width: style.borderWidth)
                : BorderSide.none,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: row,
      );
    }

    if (label == null || label!.trim().isEmpty) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            _formatNum(value),
            style: style.textStyle(
              fontSize: 15,
              fontWeight: FontWeight.w500,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: style.text,
            ),
          ),
          const SizedBox(width: 10),
          buildControl(),
        ],
      );
    }

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 40),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: style.textStyle(
                fontSize: 15,
                fontWeight: FontWeight.w400,
                color: style.text,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            _formatNum(value),
            style: style.textStyle(
              fontSize: 15,
              fontWeight: FontWeight.w500,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: style.textSecondary,
            ),
          ),
          const SizedBox(width: 10),
          buildControl(),
        ],
      ),
    );
  }
}

class _StepperHalfButton extends StatefulWidget {
  const _StepperHalfButton({
    required this.icon,
    required this.enabled,
    required this.onStep,
  });

  final IconData icon;
  final bool enabled;
  final VoidCallback onStep;

  @override
  State<_StepperHalfButton> createState() => _StepperHalfButtonState();
}

class _StepperHalfButtonState extends State<_StepperHalfButton> {
  bool _pressed = false;
  bool _hovered = false;
  Timer? _repeatDelay;
  Timer? _repeatTicker;

  void _stopRepeat() {
    _repeatDelay?.cancel();
    _repeatDelay = null;
    _repeatTicker?.cancel();
    _repeatTicker = null;
  }

  void _startHoldRepeat() {
    _stopRepeat();
    _repeatDelay = Timer(const Duration(milliseconds: 420), () {
      if (!mounted || !_pressed || !widget.enabled) return;
      _repeatTicker = Timer.periodic(const Duration(milliseconds: 110), (_) {
        if (!mounted || !_pressed || !widget.enabled) {
          _stopRepeat();
          return;
        }
        HapticFeedback.selectionClick();
        widget.onStep();
      });
    });
  }

  @override
  void didUpdateWidget(covariant _StepperHalfButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled) {
      _stopRepeat();
      if (_pressed) _pressed = false;
    }
  }

  @override
  void dispose() {
    _stopRepeat();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final bgColor = !widget.enabled
        ? Colors.transparent
        : (_pressed
            ? (style.isDark
                ? Colors.white.withValues(alpha: 0.18)
                : Colors.black.withValues(alpha: 0.12))
            : (_hovered
                ? (style.isDark
                    ? Colors.white.withValues(alpha: 0.08)
                    : Colors.black.withValues(alpha: 0.05))
                : Colors.transparent));
    return MouseRegion(
      cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) {
        _stopRepeat();
        setState(() {
          _hovered = false;
          _pressed = false;
        });
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: widget.enabled
            ? (_) {
                setState(() => _pressed = true);
                _startHoldRepeat();
              }
            : null,
        onTapUp: widget.enabled
            ? (_) {
                _stopRepeat();
                setState(() => _pressed = false);
                HapticFeedback.selectionClick();
                widget.onStep();
              }
            : null,
        onTapCancel: () {
          _stopRepeat();
          if (mounted) setState(() => _pressed = false);
        },
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 95),
          width: 47,
          height: 32,
          color: bgColor,
          child: Center(
            child: AnimatedScale(
              scale: _pressed ? 0.86 : 1.0,
              duration: const Duration(milliseconds: 80),
              child: Icon(
                widget.icon,
                size: 16,
                color: widget.enabled
                    ? style.text
                    : style.textMuted.withValues(alpha: 0.34),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 2. SwiftUI-style Gauge (Circular Ring & Linear Capacity Meter)
// ---------------------------------------------------------------------------

class GbCircularGauge extends StatelessWidget {
  const GbCircularGauge({
    super.key,
    required this.value,
    this.min = 0.0,
    this.max = 100.0,
    this.label,
    this.currentValueLabel,
    this.minLabel,
    this.maxLabel,
    this.color,
    this.size = 76.0,
    this.linear = false,
  });

  final double value;
  final double min;
  final double max;
  final String? label;
  final String? currentValueLabel;
  final String? minLabel;
  final String? maxLabel;
  final Color? color;
  final double size;
  final bool linear;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final span = max > min ? (max - min) : 1.0;
    final ratio = ((value - min) / span).clamp(0.0, 1.0);
    final accent = color ?? style.primary;
    final valText = currentValueLabel ??
        (value == value.roundToDouble() ? '${value.round()}' : value.toStringAsFixed(1));

    if (linear) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              if (label != null && label!.isNotEmpty)
                Expanded(
                  child: Text(
                    label!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: style.textStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: style.text,
                    ),
                  ),
                ),
              Text(
                valText,
                style: style.textStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: accent,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          TweenAnimationBuilder<double>(
            tween: Tween<double>(end: ratio),
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeOutCubic,
            builder: (_, animRatio, __) => GrassBagProgressBar(
              value: animRatio,
              height: 7.5,
              trackColor: style.surfaceSecondary,
              color: accent,
            ),
          ),
          if ((minLabel != null && minLabel!.isNotEmpty) ||
              (maxLabel != null && maxLabel!.isNotEmpty)) ...[
            const SizedBox(height: 4),
            Row(
              children: [
                Text(
                  minLabel ?? '',
                  style: style.textStyle(fontSize: 10.5, color: style.textMuted),
                ),
                const Spacer(),
                Text(
                  maxLabel ?? '',
                  style: style.textStyle(fontSize: 10.5, color: style.textMuted),
                ),
              ],
            ),
          ],
        ],
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          width: size,
          height: size,
          child: TweenAnimationBuilder<double>(
            tween: Tween<double>(end: ratio),
            duration: const Duration(milliseconds: 340),
            curve: Curves.easeOutCubic,
            builder: (_, animRatio, child) => CustomPaint(
              painter: _GaugeArcPainter(
                ratio: animRatio,
                trackColor: style.isDark
                    ? Colors.white.withValues(alpha: 0.13)
                    : Colors.black.withValues(alpha: 0.08),
                fillColor: accent,
                strokeWidth: (size * 0.11).clamp(5.0, 10.0),
              ),
              child: child,
            ),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    valText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: style.textStyle(
                      fontSize: (size * 0.23).clamp(12.0, 22.0),
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.4,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: style.text,
                    ),
                  ),
                  if (label != null && label!.isNotEmpty && size >= 68)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Text(
                        label!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: style.textStyle(
                          fontSize: (size * 0.13).clamp(9.0, 11.5),
                          fontWeight: FontWeight.w500,
                          color: style.textMuted,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        if (label != null && label!.isNotEmpty && size < 68) ...[
          const SizedBox(height: 4),
          Text(
            label!,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style.textStyle(fontSize: 11, color: style.textSecondary),
          ),
        ],
        if ((minLabel != null && minLabel!.isNotEmpty) ||
            (maxLabel != null && maxLabel!.isNotEmpty)) ...[
          const SizedBox(height: 2),
          SizedBox(
            width: size,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    minLabel ?? '',
                    style: style.textStyle(
                      fontSize: 9.5,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: style.textMuted,
                    ),
                  ),
                  Text(
                    maxLabel ?? '',
                    style: style.textStyle(
                      fontSize: 9.5,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: style.textMuted,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _GaugeArcPainter extends CustomPainter {
  const _GaugeArcPainter({
    required this.ratio,
    required this.trackColor,
    required this.fillColor,
    required this.strokeWidth,
  });

  final double ratio;
  final Color trackColor;
  final Color fillColor;
  final double strokeWidth;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (math.min(size.width, size.height) - strokeWidth) / 2;
    final rect = Rect.fromCircle(center: center, radius: radius);
    const startAngle = math.pi * 0.78;
    const sweepMax = math.pi * 1.44;

    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(rect, startAngle, sweepMax, false, trackPaint);

    if (ratio > 0.001) {
      final hiColor = Color.lerp(fillColor, Colors.white, 0.22)!;
      final fillPaint = Paint()
        ..shader = SweepGradient(
          startAngle: startAngle,
          endAngle: startAngle + sweepMax,
          colors: [fillColor.withValues(alpha: 0.85), fillColor, hiColor],
          stops: const [0.0, 0.65, 1.0],
        ).createShader(rect)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round;
      canvas.drawArc(rect, startAngle, sweepMax * ratio, false, fillPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _GaugeArcPainter old) =>
      old.ratio != ratio ||
      old.trackColor != trackColor ||
      old.fillColor != fillColor ||
      old.strokeWidth != strokeWidth;
}

// ---------------------------------------------------------------------------
// 3. Picker Control (`menu` | `segmented` | `wheel` | `inline`)
// ---------------------------------------------------------------------------

class GbPickerOption {
  const GbPickerOption({
    required this.value,
    required this.label,
    this.subtitle,
    this.icon,
  });

  final String value;
  final String label;
  final String? subtitle;
  final IconData? icon;
}

class GbPickerControl extends StatelessWidget {
  const GbPickerControl({
    super.key,
    this.title,
    required this.options,
    required this.selectedValue,
    required this.onChanged,
    this.style = 'menu',
    required this.tier,
  });

  final String? title;
  final List<GbPickerOption> options;
  final String selectedValue;
  final ValueChanged<String>? onChanged;
  final String style;
  final GrassBagGlassTier tier;

  Future<void> _openPicker(BuildContext context) async {
    if (options.isEmpty || onChanged == null) return;
    HapticFeedback.selectionClick();
    if (style == 'wheel') {
      var initialIdx = options.indexWhere((o) => o.value == selectedValue);
      if (initialIdx < 0) initialIdx = 0;
      await showGrassBagSheet<void>(
        context,
        title: title?.isNotEmpty == true ? title! : '选择选项',
        icon: CupertinoIcons.chevron_up_chevron_down,
        bodyBuilder: (sheetCtx) => _GbWheelPickerSheetBody(
          options: options,
          initialIndex: initialIdx,
          tier: tier,
          onConfirm: (value) {
            Navigator.of(sheetCtx).pop();
            onChanged?.call(value);
          },
        ),
      );
      return;
    }

    // Authentic iOS `Picker(.menu)` floating Liquid Glass anchored popover for <= 10 options!
    final ro = context.findRenderObject();
    if (options.length <= 10 && ro is RenderBox && ro.hasSize && ro.attached) {
      final targetRect = ro.localToGlobal(Offset.zero) & ro.size;
      await showGrassBagGlassContextMenu(
        context,
        tier: tier,
        targetRect: targetRect,
        globalAnchor: targetRect.centerRight,
        headerTitle: (title != null && title!.trim().isNotEmpty) ? title!.trim() : null,
        items: [
          for (final o in options)
            GrassBagContextMenuItem(
              label: o.label,
              subtitle: o.subtitle,
              icon: o.value == selectedValue
                  ? CupertinoIcons.checkmark
                  : (o.icon ?? CupertinoIcons.circle),
              selected: o.value == selectedValue,
              onTap: () {
                HapticFeedback.selectionClick();
                onChanged?.call(o.value);
              },
            ),
        ],
      );
      return;
    }

    await showGrassBagSheet<void>(
      context,
      title: title?.isNotEmpty == true ? title! : '选择选项',
      icon: CupertinoIcons.list_bullet,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        return GrassBagSheetSection(
          children: [
            for (final o in options)
              GrassBagListTile(
                leading: o.icon != null
                    ? GrassBagFrostedIconBadge(
                        icon: o.icon!,
                        accent: t.primary,
                        size: 30,
                        iconSize: 14,
                      )
                    : null,
                title: Text(o.label),
                subtitle: o.subtitle != null && o.subtitle!.isNotEmpty ? Text(o.subtitle!) : null,
                trailing: o.value == selectedValue
                    ? Icon(CupertinoIcons.checkmark, size: 16, color: t.primary)
                    : null,
                onTap: () {
                  HapticFeedback.selectionClick();
                  Navigator.of(sheetCtx).pop();
                  onChanged?.call(o.value);
                },
              ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (options.isEmpty) return const SizedBox.shrink();
    final iosStyle = GrassBagIos27Style.of(context);
    final selectedIdx = options.indexWhere((o) => o.value == selectedValue);
    final activeOpt = selectedIdx >= 0 ? options[selectedIdx] : options.first;
    final inCard = GbGroupedCardScope.isInside(context);

    if (style == 'wheel' && !inCard) {
      return _GbInlineWheelPicker(
        options: options,
        selectedValue: selectedValue,
        onChanged: onChanged,
      );
    }

    if (style == 'inline') {
      final rows = <Widget>[];
      for (var i = 0; i < options.length; i++) {
        final o = options[i];
        rows.add(
          GrassBagListTile(
            title: Text(
              o.label,
              style: iosStyle.textStyle(fontSize: 14.8, color: iosStyle.text),
            ),
            subtitle: o.subtitle != null
                ? Text(
                    o.subtitle!,
                    style: iosStyle.textStyle(
                      fontSize: 12.2,
                      color: iosStyle.textMuted,
                    ),
                  )
                : null,
            trailing: o.value == activeOpt.value
                ? Icon(
                    CupertinoIcons.checkmark,
                    size: 17,
                    color: iosStyle.primary,
                  )
                : null,
            onTap: onChanged != null
                ? () {
                    HapticFeedback.selectionClick();
                    onChanged?.call(o.value);
                  }
                : null,
          ),
        );
        if (!inCard && i + 1 < options.length) {
          rows.add(
            Divider(
              height: 0.5,
              thickness: 0.5,
              indent: 14,
              endIndent: 14,
              color: iosStyle.border,
            ),
          );
        }
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (title != null && title!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6, left: 2),
              child: Text(
                title!,
                style: iosStyle.textStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: iosStyle.textSecondary,
                ),
              ),
            ),
          if (inCard)
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: rows,
            )
          else
            GrassBagNeutralGlassCard(
              borderRadius: iosStyle.scaleRadius(18),
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: GbGroupedCardScope(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: rows,
                ),
              ),
            ),
        ],
      );
    }

    return GrassBagListTile(
      contentPadding: inCard
          ? const EdgeInsets.symmetric(horizontal: 0, vertical: 6)
          : const EdgeInsets.symmetric(horizontal: 15, vertical: 11),
      title: Text(
        title?.isNotEmpty == true ? title! : '选择',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: iosStyle.textStyle(fontSize: 15, color: iosStyle.text),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 165),
            child: Text(
              activeOpt.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: iosStyle.textStyle(
                fontSize: 15,
                fontWeight: FontWeight.w400,
                color: iosStyle.textSecondary,
              ),
            ),
          ),
          const SizedBox(width: 4),
          Icon(
            CupertinoIcons.chevron_up_chevron_down,
            size: 13,
            color: iosStyle.textMuted,
          ),
        ],
      ),
      onTap: onChanged != null ? () => unawaited(_openPicker(context)) : null,
    );
  }
}

class _GbWheelPickerSheetBody extends StatefulWidget {
  const _GbWheelPickerSheetBody({
    required this.options,
    required this.initialIndex,
    required this.tier,
    required this.onConfirm,
  });

  final List<GbPickerOption> options;
  final int initialIndex;
  final GrassBagGlassTier tier;
  final ValueChanged<String> onConfirm;

  @override
  State<_GbWheelPickerSheetBody> createState() => _GbWheelPickerSheetBodyState();
}

class _GbWheelPickerSheetBodyState extends State<_GbWheelPickerSheetBody> {
  late final FixedExtentScrollController _controller;
  late int _selectedIdx;

  @override
  void initState() {
    super.initState();
    _selectedIdx = widget.options.isEmpty
        ? 0
        : widget.initialIndex.clamp(0, widget.options.length - 1);
    _controller = FixedExtentScrollController(initialItem: _selectedIdx);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final st = GrassBagTokens.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SizedBox(
          height: 196,
          child: CupertinoTheme(
            data: CupertinoThemeData(
              brightness: st.isDark ? Brightness.dark : Brightness.light,
            ),
            child: CupertinoPicker(
              scrollController: _controller,
              itemExtent: 38,
              magnification: 1.08,
              useMagnifier: true,
              onSelectedItemChanged: (idx) {
                HapticFeedback.selectionClick();
                _selectedIdx = idx;
              },
              children: [
                for (final o in widget.options)
                  Center(
                    child: Text(
                      o.label,
                      style: TextStyle(fontSize: 17, color: st.text),
                    ),
                  ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 10),
        GrassBagPrimaryGlassButton(
          label: '完成',
          height: 42,
          tier: widget.tier,
          onTap: () {
            if (widget.options.isEmpty) return;
            final safeIdx = _selectedIdx.clamp(0, widget.options.length - 1);
            widget.onConfirm(widget.options[safeIdx].value);
          },
        ),
      ],
    );
  }
}

class _GbInlineWheelPicker extends StatefulWidget {
  const _GbInlineWheelPicker({
    required this.options,
    required this.selectedValue,
    required this.onChanged,
  });

  final List<GbPickerOption> options;
  final String selectedValue;
  final ValueChanged<String>? onChanged;

  @override
  State<_GbInlineWheelPicker> createState() => _GbInlineWheelPickerState();
}

class _GbInlineWheelPickerState extends State<_GbInlineWheelPicker> {
  late final FixedExtentScrollController _controller;
  bool _suppressChangeCallback = false;

  static int _resolveIndex(List<GbPickerOption> options, String selectedValue) {
    if (options.isEmpty) return 0;
    final idx = options.indexWhere((o) => o.value == selectedValue);
    return idx >= 0 ? idx : 0;
  }

  @override
  void initState() {
    super.initState();
    _controller = FixedExtentScrollController(
      initialItem: _resolveIndex(widget.options, widget.selectedValue),
    );
  }

  @override
  void didUpdateWidget(covariant _GbInlineWheelPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    final nextIdx = _resolveIndex(widget.options, widget.selectedValue);
    final selectionOrOptionsChanged =
        oldWidget.selectedValue != widget.selectedValue ||
            oldWidget.options.length != widget.options.length;
    if (selectionOrOptionsChanged &&
        _controller.hasClients &&
        _controller.selectedItem != nextIdx) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_controller.hasClients) return;
        final targetIdx = _resolveIndex(widget.options, widget.selectedValue);
        if (_controller.selectedItem != targetIdx) {
          _suppressChangeCallback = true;
          try {
            _controller.jumpToItem(targetIdx);
          } finally {
            _suppressChangeCallback = false;
          }
        }
      });
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final iosStyle = GrassBagIos27Style.of(context);
    return SizedBox(
      height: 160,
      child: CupertinoTheme(
        data: CupertinoThemeData(
          brightness: iosStyle.isDark ? Brightness.dark : Brightness.light,
        ),
        child: CupertinoPicker(
          scrollController: _controller,
          itemExtent: 36,
          magnification: 1.06,
          useMagnifier: true,
          onSelectedItemChanged: widget.onChanged != null
              ? (idx) {
                  if (_suppressChangeCallback) return;
                  if (idx < 0 || idx >= widget.options.length) return;
                  HapticFeedback.selectionClick();
                  widget.onChanged!(widget.options[idx].value);
                }
              : null,
          children: [
            for (final o in widget.options)
              Center(
                child: Text(
                  o.label,
                  style: iosStyle.textStyle(fontSize: 16, color: iosStyle.text),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 4. Date & Time Picker Control (Authentic iOS Compact Pill + Dark-Safe Wheel)
// ---------------------------------------------------------------------------

class GbDatePickerControl extends StatelessWidget {
  const GbDatePickerControl({
    super.key,
    this.title,
    required this.value,
    required this.onChanged,
    this.mode = 'date',
    required this.tier,
  });

  final String? title;
  final DateTime value;
  final ValueChanged<DateTime>? onChanged;
  /// `date` | `time` | `dateAndTime`
  final String mode;
  final GrassBagGlassTier tier;

  String _two(int n) => n.toString().padLeft(2, '0');
  String _formatDate() => '${value.year}年${value.month}月${value.day}日';
  String _formatTime() => '${_two(value.hour)}:${_two(value.minute)}';

  Future<void> _openSheet(BuildContext context, {CupertinoDatePickerMode? overrideMode}) async {
    if (onChanged == null) return;
    HapticFeedback.selectionClick();
    var picked = value;
    final cupMode = overrideMode ??
        switch (mode.toLowerCase()) {
          'time' || 'hourandminute' => CupertinoDatePickerMode.time,
          'datetime' || 'dateandtime' => CupertinoDatePickerMode.dateAndTime,
          _ => CupertinoDatePickerMode.date,
        };
    await showGrassBagSheet<void>(
      context,
      title: title?.isNotEmpty == true ? title! : '选择日期与时间',
      icon: cupMode == CupertinoDatePickerMode.time
          ? CupertinoIcons.clock
          : CupertinoIcons.calendar,
      bodyBuilder: (sheetCtx) {
        final st = GrassBagTokens.of(sheetCtx);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 212,
              child: CupertinoTheme(
                data: CupertinoThemeData(
                  brightness: st.isDark ? Brightness.dark : Brightness.light,
                  primaryColor: st.primary,
                ),
                child: CupertinoDatePicker(
                  mode: cupMode,
                  use24hFormat: true,
                  initialDateTime: value,
                  onDateTimeChanged: (dt) => picked = dt,
                ),
              ),
            ),
            const SizedBox(height: 10),
            GrassBagPrimaryGlassButton(
              label: '完成',
              height: 42,
              tier: tier,
              onTap: () {
                Navigator.of(sheetCtx).pop();
                onChanged?.call(picked);
              },
            ),
          ],
        );
      },
    );
  }

  Widget _buildPill(
    BuildContext context,
    GrassBagIos27Style style,
    String label,
    VoidCallback? onTap,
  ) {
    return MouseRegion(
      cursor: onTap != null ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: ShapeDecoration(
            color: style.miniTheme != null
                ? style.surfaceSecondary
                : (style.isDark
                    ? const Color(0x3D767680)
                    : const Color(0x1A767680)),
            shape: RoundedSuperellipseBorder(
              borderRadius: BorderRadius.circular(style.scaleRadius(8.5)),
              side: style.surfaceStyle == MiniAppSurfaceStyle.outlined
                  ? BorderSide(color: style.border, width: style.borderWidth)
                  : BorderSide.none,
            ),
          ),
          child: Text(
            label,
            style: style.textStyle(
              fontSize: 14.5,
              fontWeight: FontWeight.w500,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: style.text,
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final normMode = mode.toLowerCase();
    final isDateTime = normMode == 'datetime' || normMode == 'dateandtime';
    final isTimeOnly = normMode == 'time' || normMode == 'hourandminute';
    final inCard = GbGroupedCardScope.isInside(context);

    return GrassBagListTile(
      contentPadding: inCard
          ? const EdgeInsets.symmetric(horizontal: 0, vertical: 6)
          : const EdgeInsets.symmetric(horizontal: 15, vertical: 10),
      title: Text(
        title?.isNotEmpty == true ? title! : '日期',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style.textStyle(fontSize: 15, color: style.text),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!isTimeOnly)
            _buildPill(
              context,
              style,
              _formatDate(),
              onChanged != null
                  ? () => unawaited(_openSheet(context, overrideMode: CupertinoDatePickerMode.date))
                  : null,
            ),
          if (isDateTime) const SizedBox(width: 6),
          if (isTimeOnly || isDateTime)
            _buildPill(
              context,
              style,
              _formatTime(),
              onChanged != null
                  ? () => unawaited(_openSheet(context, overrideMode: CupertinoDatePickerMode.time))
                  : null,
            ),
        ],
      ),
      onTap: onChanged != null ? () => unawaited(_openSheet(context)) : null,
    );
  }
}

// ---------------------------------------------------------------------------
// 5. Color Picker Control (Authentic Apple `UIColorWell` Rainbow Ring + HSV)
// ---------------------------------------------------------------------------

class GbColorPickerControl extends StatelessWidget {
  const GbColorPickerControl({
    super.key,
    this.title,
    required this.hexColor,
    required this.onChanged,
  });

  final String? title;
  final String hexColor;
  final ValueChanged<String>? onChanged;

  static const List<({String name, String hex, Color color})> _swatches = [
    (name: 'Blue', hex: '#007AFF', color: Color(0xFF007AFF)),
    (name: 'Teal', hex: '#14B8A6', color: Color(0xFF14B8A6)),
    (name: 'Mint', hex: '#00C7BE', color: Color(0xFF00C7BE)),
    (name: 'Cyan', hex: '#32ADE6', color: Color(0xFF32ADE6)),
    (name: 'Indigo', hex: '#5856D6', color: Color(0xFF5856D6)),
    (name: 'Purple', hex: '#AF52DE', color: Color(0xFFAF52DE)),
    (name: 'Pink', hex: '#FF2D55', color: Color(0xFFFF2D55)),
    (name: 'Red', hex: '#FF3B30', color: Color(0xFFFF3B30)),
    (name: 'Orange', hex: '#FF9500', color: Color(0xFFFF9500)),
    (name: 'Yellow', hex: '#FFCC00', color: Color(0xFFFFCC00)),
    (name: 'Green', hex: '#34C759', color: Color(0xFF34C759)),
    (name: 'Slate', hex: '#8E8E93', color: Color(0xFF8E8E93)),
  ];

  static String _toHex(Color c) {
    int ch(double v) => (v * 255.0).round().clamp(0, 255);
    return '#${ch(c.r).toRadixString(16).padLeft(2, '0')}'
            '${ch(c.g).toRadixString(16).padLeft(2, '0')}'
            '${ch(c.b).toRadixString(16).padLeft(2, '0')}'
        .toUpperCase();
  }

  static Color parseHex(String raw, {Color fallback = const Color(0xFF007AFF)}) {
    var clean = raw.trim().replaceFirst('#', '');
    if (clean.length == 3) {
      clean = '${clean[0]}${clean[0]}${clean[1]}${clean[1]}${clean[2]}${clean[2]}';
    }
    if (clean.length == 6) clean = 'FF$clean';
    if (clean.length == 8) {
      final v = int.tryParse(clean, radix: 16);
      if (v != null) return Color(v);
    }
    return fallback;
  }

  Future<void> _openSheet(BuildContext context) async {
    if (onChanged == null) return;
    HapticFeedback.selectionClick();
    final initialColor = parseHex(hexColor, fallback: const Color(0xFF007AFF));
    var hsv = HSVColor.fromColor(initialColor);
    final hexCtrl = TextEditingController(text: _toHex(initialColor));
    try {
      await showGrassBagSheet<void>(
        context,
        title: title?.isNotEmpty == true ? title! : '选择颜色',
        icon: CupertinoIcons.paintbrush_fill,
        bodyBuilder: (sheetCtx) {
          final t = GrassBagTokens.of(sheetCtx);
          return StatefulBuilder(
            builder: (innerCtx, setSheetState) {
              final style = GrassBagIos27Style.of(innerCtx);
              final preview = hsv.toColor();
              final activeUpper = _toHex(preview);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Curated iOS System Color Swatches
                  Wrap(
                    spacing: 12,
                    runSpacing: 12,
                    children: [
                      for (final sw in _swatches)
                        MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            onTap: () {
                              HapticFeedback.selectionClick();
                              setSheetState(() {
                                hsv = HSVColor.fromColor(sw.color);
                                hexCtrl.text = sw.hex;
                              });
                            },
                            child: SizedBox(
                              width: 46,
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    key: ValueKey('gb-color-picker-swatch-${sw.hex.toUpperCase()}'),
                                    width: 38,
                                    height: 38,
                                    decoration: BoxDecoration(
                                      color: sw.color,
                                      shape: BoxShape.circle,
                                      border: (sw.hex.toUpperCase() == activeUpper ||
                                              style.highContrast)
                                          ? Border.all(
                                              color: sw.hex.toUpperCase() == activeUpper
                                                  ? t.text
                                                  : style.borderStrong,
                                              width: sw.hex.toUpperCase() == activeUpper
                                                  ? 2.5
                                                  : 1.0,
                                            )
                                          : null,
                                    ),
                                    child: sw.hex.toUpperCase() == activeUpper
                                        ? Icon(
                                            CupertinoIcons.checkmark,
                                            size: 16,
                                            color: sw.color.computeLuminance() > 0.55
                                                ? Colors.black87
                                                : Colors.white,
                                          )
                                        : null,
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    sw.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 10.5, color: t.text3),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  // Interactive iOS Hue Spectrum Bar
                  Text('色相', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.text3)),
                  const SizedBox(height: 6),
                  _GbHueSpectrumSlider(
                    hue: hsv.hue,
                    onChanged: (nextHue) {
                      setSheetState(() {
                        hsv = hsv.withHue(nextHue);
                        hexCtrl.text = _toHex(hsv.toColor());
                      });
                    },
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Container(
                        key: const ValueKey('gb-color-picker-preview'),
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          color: preview,
                          shape: BoxShape.circle,
                          border: style.highContrast
                              ? Border.all(color: style.borderStrong, width: 1.0)
                              : null,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: GrassBagTextField(
                          controller: hexCtrl,
                          placeholder: '#RRGGBB',
                          insideGlass: true,
                          onChanged: (raw) {
                            final norm = raw.trim().startsWith('#') ? raw.trim() : '#${raw.trim()}';
                            if (RegExp(r'^#(?:[0-9A-Fa-f]{3}|[0-9A-Fa-f]{6})$').hasMatch(norm)) {
                              setSheetState(() {
                                hsv = HSVColor.fromColor(parseHex(norm, fallback: preview));
                              });
                            }
                          },
                          onSubmitted: (raw) {
                            final norm = raw.trim().startsWith('#') ? raw.trim() : '#${raw.trim()}';
                            if (RegExp(r'^#(?:[0-9A-Fa-f]{3}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$')
                                .hasMatch(norm)) {
                              HapticFeedback.selectionClick();
                              Navigator.of(sheetCtx).pop();
                              onChanged?.call(norm.toUpperCase());
                            }
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      GrassBagPrimaryGlassButton(
                        label: '应用',
                        height: 36,
                        tier: resolveAmbientGlassTier(sheetCtx),
                        onTap: () {
                          HapticFeedback.selectionClick();
                          Navigator.of(sheetCtx).pop();
                          onChanged?.call(_toHex(hsv.toColor()));
                        },
                      ),
                    ],
                  ),
                ],
              );
            },
          );
        },
      );
    } finally {
      hexCtrl.dispose();
    }
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final current = parseHex(hexColor, fallback: style.primary);
    final inCard = GbGroupedCardScope.isInside(context);
    return GrassBagListTile(
      contentPadding: inCard
          ? const EdgeInsets.symmetric(horizontal: 0, vertical: 6)
          : const EdgeInsets.symmetric(horizontal: 15, vertical: 10),
      title: Text(
        title?.isNotEmpty == true ? title! : '颜色',
        style: style.textStyle(fontSize: 15, color: style.text),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            hexColor.toUpperCase(),
            style: TextStyle(
              fontSize: 12,
              fontFamily: 'SF Mono',
              fontFamilyFallback: const ['Menlo', 'monospace'],
              color: style.textMuted,
            ),
          ),
          const SizedBox(width: 9),
          // Authentic Apple `UIColorWell`: conic rainbow outer ring + inner color dot
          Container(
            width: 28,
            height: 28,
            padding: const EdgeInsets.all(2.4),
            decoration: const BoxDecoration(
              shape: BoxShape.circle,
              gradient: SweepGradient(
                colors: [
                  Color(0xFFFF3B30),
                  Color(0xFFFF9500),
                  Color(0xFFFFCC00),
                  Color(0xFF34C759),
                  Color(0xFF007AFF),
                  Color(0xFFAF52DE),
                  Color(0xFFFF2D55),
                  Color(0xFFFF3B30),
                ],
              ),
            ),
            child: Container(
              padding: const EdgeInsets.all(2.2),
              decoration: BoxDecoration(
                color: style.surfaceSolid,
                shape: BoxShape.circle,
              ),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: current,
                  shape: BoxShape.circle,
                ),
              ),
            ),
          ),
        ],
      ),
      onTap: onChanged != null ? () => unawaited(_openSheet(context)) : null,
    );
  }
}

class _GbHueSpectrumSlider extends StatelessWidget {
  const _GbHueSpectrumSlider({
    required this.hue,
    required this.onChanged,
  });

  final double hue;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 28,
      child: LayoutBuilder(
        builder: (_, box) {
          final w = box.maxWidth.isFinite ? box.maxWidth : 240.0;
          final norm = (hue / 360.0).clamp(0.0, 1.0);
          void update(double dx) {
            final next = ((dx / math.max(1.0, w)).clamp(0.0, 1.0)) * 360.0;
            onChanged(next);
          }

          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (d) => update(d.localPosition.dx),
            onHorizontalDragUpdate: (d) => update(d.localPosition.dx),
            child: Stack(
              alignment: Alignment.centerLeft,
              children: [
                Container(
                  height: 12,
                  decoration: ShapeDecoration(
                    shape: const StadiumBorder(),
                    gradient: const LinearGradient(
                      colors: [
                        Color(0xFFFF0000),
                        Color(0xFFFFFF00),
                        Color(0xFF00FF00),
                        Color(0xFF00FFFF),
                        Color(0xFF0000FF),
                        Color(0xFFFF00FF),
                        Color(0xFFFF0000),
                      ],
                    ),
                  ),
                ),
                Positioned(
                  left: (norm * (w - 24)).clamp(0.0, math.max(0.0, w - 24)),
                  child: Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      color: HSVColor.fromAHSV(1, hue, 1, 1).toColor(),
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white, width: 2.8),
                      boxShadow: const [
                        BoxShadow(
                          color: Color(0x38000000),
                          blurRadius: 6,
                          offset: Offset(0, 2),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 6. DisclosureGroup (Animated Expandable Section)
// ---------------------------------------------------------------------------

class GbDisclosureGroup extends StatefulWidget {
  const GbDisclosureGroup({
    super.key,
    required this.title,
    this.labelWidget,
    this.subtitle,
    this.icon,
    this.initiallyExpanded = false,
    this.expanded,
    this.onExpandedChanged,
    required this.child,
  });

  final String title;
  final Widget? labelWidget;
  final String? subtitle;
  final IconData? icon;
  final bool initiallyExpanded;
  final bool? expanded;
  final ValueChanged<bool>? onExpandedChanged;
  final Widget child;

  @override
  State<GbDisclosureGroup> createState() => _GbDisclosureGroupState();
}

class _GbDisclosureGroupState extends State<GbDisclosureGroup> {
  late bool _expanded;

  bool get _isExpanded => widget.expanded ?? _expanded;

  @override
  void initState() {
    super.initState();
    _expanded = widget.expanded ?? widget.initiallyExpanded;
  }

  @override
  void didUpdateWidget(covariant GbDisclosureGroup oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.expanded != null && widget.expanded != _expanded) {
      _expanded = widget.expanded!;
    }
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final expanded = _isExpanded;
    final inCard = GbGroupedCardScope.isInside(context);
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              HapticFeedback.selectionClick();
              final next = !expanded;
              setState(() => _expanded = next);
              widget.onExpandedChanged?.call(next);
            },
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 38),
              child: Row(
                children: [
                  if (widget.icon != null) ...[
                    GrassBagFrostedIconBadge(
                      icon: widget.icon!,
                      accent: style.primary,
                      size: 30,
                      iconSize: 15,
                    ),
                    const SizedBox(width: 10),
                  ],
                  Expanded(
                    child: widget.labelWidget ??
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              widget.title,
                              style: style.textStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w500,
                                color: style.text,
                              ),
                            ),
                            if (widget.subtitle != null && widget.subtitle!.isNotEmpty)
                              Text(
                                widget.subtitle!,
                                style: style.textStyle(
                                  fontSize: 12,
                                  color: style.textMuted,
                                ),
                              ),
                          ],
                        ),
                  ),
                  AnimatedRotation(
                    turns: expanded ? 0.25 : 0.0,
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOutCubic,
                    child: Icon(
                      CupertinoIcons.chevron_right,
                      size: 14,
                      color: expanded ? style.primary : style.textMuted,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        ClipRect(
          child: AnimatedSize(
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            alignment: Alignment.topCenter,
            child: expanded
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Divider(
                          height: 0.5,
                          thickness: 0.5,
                          color: style.border,
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: widget.child,
                      ),
                    ],
                  )
                : const SizedBox.shrink(),
          ),
        ),
      ],
    );
    if (inCard) return body;
    return GrassBagNeutralGlassCard(
      borderRadius: style.scaleRadius(18),
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
      child: GbGroupedCardScope(child: body),
    );
  }
}

// ---------------------------------------------------------------------------
// 7. Apple iOS UISearchBar (Live Clear Button + Smooth Animated Cancel)
// ---------------------------------------------------------------------------

class GbSearchBar extends StatefulWidget {
  const GbSearchBar({
    super.key,
    required this.value,
    this.placeholder = '搜索…',
    required this.onChanged,
    this.onSubmitted,
  });

  final String value;
  final String placeholder;
  final ValueChanged<String> onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  State<GbSearchBar> createState() => _GbSearchBarState();
}

class _GbSearchBarState extends State<GbSearchBar> {
  late final TextEditingController _ctrl;
  late final FocusNode _focusNode;
  bool _focused = false;
  bool _hasText = false;

  void _syncHasText() {
    final next = _ctrl.text.isNotEmpty;
    if (next != _hasText && mounted) {
      setState(() => _hasText = next);
    }
  }

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.value)..addListener(_syncHasText);
    _hasText = widget.value.isNotEmpty;
    _focusNode = FocusNode()
      ..addListener(() {
        if (mounted) setState(() => _focused = _focusNode.hasFocus);
      });
  }

  @override
  void didUpdateWidget(covariant GbSearchBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.value != _ctrl.text) {
      _ctrl.value = TextEditingValue(
        text: widget.value,
        selection: TextSelection.collapsed(offset: widget.value.length),
      );
      _hasText = widget.value.isNotEmpty;
    }
  }

  @override
  void dispose() {
    _ctrl.removeListener(_syncHasText);
    _focusNode.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final isOutlined = style.surfaceStyle == MiniAppSurfaceStyle.outlined;
    return Row(
      children: [
        Expanded(
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            height: 36,
            padding: const EdgeInsets.only(left: 11, right: 4),
            decoration: ShapeDecoration(
              color: style.miniTheme != null
                  ? (isOutlined ? style.surfaceSolid : style.surfaceSecondary)
                  : (style.isDark
                      ? const Color(0x36767680)
                      : const Color(0x1A767680)),
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(style.scaleRadius(11)),
                side: BorderSide(
                  color: _focused
                      ? style.primary.withValues(alpha: 0.55)
                      : (isOutlined ? style.border : Colors.transparent),
                  width: _focused ? 1.1 : style.borderWidth,
                ),
              ),
            ),
            child: Row(
              children: [
                Icon(
                  CupertinoIcons.search,
                  size: 16,
                  color: _focused ? style.primary : style.textMuted,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: TextField(
                    controller: _ctrl,
                    focusNode: _focusNode,
                    onChanged: widget.onChanged,
                    onSubmitted: widget.onSubmitted,
                    textInputAction: TextInputAction.search,
                    style: style.textStyle(
                      fontSize: 15,
                      color: style.text,
                      letterSpacing: -0.15,
                    ),
                    decoration: InputDecoration.collapsed(
                      hintText: widget.placeholder,
                      hintStyle: style.textStyle(
                        fontSize: 15,
                        color: style.textMuted,
                        letterSpacing: -0.15,
                      ),
                    ),
                  ),
                ),
                if (_hasText)
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        _ctrl.clear();
                        widget.onChanged('');
                      },
                      child: SizedBox(
                        width: 28,
                        height: 28,
                        child: Center(
                          child: Icon(
                            CupertinoIcons.xmark_circle_fill,
                            size: 16,
                            color: style.textMuted,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        AnimatedSize(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          child: _focused
              ? Padding(
                  padding: const EdgeInsets.only(left: 8),
                  child: MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () {
                        HapticFeedback.selectionClick();
                        _ctrl.clear();
                        widget.onChanged('');
                        _focusNode.unfocus();
                      },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                        child: Text(
                          '取消',
                          style: style.textStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w500,
                            color: style.primary,
                          ),
                        ),
                      ),
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
      ],
    );
  }
}

// ---------------------------------------------------------------------------
// 8. Sparkline & Multi-Series Chart (Bar / Line / Area / Pie)
// ---------------------------------------------------------------------------

class GbSparklineChart extends StatelessWidget {
  const GbSparklineChart({
    super.key,
    required this.values,
    this.color,
    this.height = 48.0,
    this.filled = true,
  });

  final List<double> values;
  final Color? color;
  final double height;
  final bool filled;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    if (values.isEmpty) return SizedBox(height: height);
    return SizedBox(
      height: height,
      width: double.infinity,
      child: CustomPaint(
        painter: _SparklinePainter(
          values: values,
          color: color ?? style.primary,
          filled: filled,
        ),
      ),
    );
  }
}

class _SparklinePainter extends CustomPainter {
  const _SparklinePainter({
    required this.values,
    required this.color,
    required this.filled,
  });

  final List<double> values;
  final Color color;
  final bool filled;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.isEmpty || size.width <= 2 || size.height <= 2) return;
    final minV = values.reduce(math.min);
    final maxV = values.reduce(math.max);
    final range = (maxV - minV).abs() < 1e-9 ? 1.0 : (maxV - minV);
    final padY = 5.0;
    final usableH = math.max(1.0, size.height - padY * 2);

    final pts = <Offset>[];
    for (var i = 0; i < values.length; i++) {
      final x = values.length == 1 ? size.width / 2 : (i / (values.length - 1)) * size.width;
      final norm = ((values[i] - minV) / range).clamp(0.0, 1.0);
      final y = padY + (1.0 - norm) * usableH;
      pts.add(Offset(x, y));
    }

    final path = Path()..moveTo(pts.first.dx, pts.first.dy);
    for (var i = 1; i < pts.length; i++) {
      final prev = pts[i - 1];
      final cur = pts[i];
      final midX = (prev.dx + cur.dx) / 2;
      path.cubicTo(midX, prev.dy, midX, cur.dy, cur.dx, cur.dy);
    }

    if (filled && pts.length >= 2) {
      final area = Path.from(path)
        ..lineTo(pts.last.dx, size.height)
        ..lineTo(pts.first.dx, size.height)
        ..close();
      final fillPaint = Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [color.withValues(alpha: 0.28), color.withValues(alpha: 0.0)],
        ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));
      canvas.drawPath(area, fillPaint);
    }

    final linePaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    canvas.drawPath(path, linePaint);

    // Highlight latest point
    canvas.drawCircle(pts.last, 3.2, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant _SparklinePainter old) =>
      old.values != values || old.color != color || old.filled != filled;
}

/// Mark types supported by [GbMiniChartView] (Swift Charts 1:1 parity).
enum GbChartMarkType { bar, line, area, point, rule, sector }

/// Placement for the chart series legend (`chartLegend`).
enum GbChartLegendPosition { hidden, top, bottom }

/// Axis configuration for `chartXAxis` and `chartYAxis`.
@immutable
class GbChartAxisConfig {
  const GbChartAxisConfig({
    this.visible = true,
    this.showGridLines = true,
    this.dashedGridLines = true,
    this.tickCount = 3,
    this.valueFormatter,
    this.labelFormatter,
    this.gridColor,
  });

  final bool visible;
  final bool showGridLines;
  final bool dashedGridLines;
  final int tickCount;
  final String Function(double value)? valueFormatter;
  final String Function(String label)? labelFormatter;
  final Color? gridColor;

  static const GbChartAxisConfig hidden = GbChartAxisConfig(
    visible: false,
    showGridLines: false,
  );
}

/// Custom domain for `chartXScale` / `chartYScale`.
@immutable
class GbChartScaleDomain {
  const GbChartScaleDomain({
    this.min,
    this.max,
    this.categories,
  });

  final double? min;
  final double? max;
  final List<String>? categories;
}

/// Horizontal or vertical reference rule (`RuleMark`).
@immutable
class GbChartRuleMark {
  const GbChartRuleMark({
    this.y,
    this.xIndex,
    this.label,
    this.color,
    this.dashed = true,
    this.strokeWidth = 1.4,
  });

  final double? y;
  final int? xIndex;
  final String? label;
  final Color? color;
  final bool dashed;
  final double strokeWidth;
}

/// Active touch/crosshair selection snapshot passed to `chartOverlay` and
/// selection callbacks.
@immutable
class GbChartSelection {
  const GbChartSelection({
    required this.index,
    required this.xLabel,
    required this.primaryDatum,
    required this.matchedData,
    required this.normalizedX,
    this.anchorOffset = Offset.zero,
  });

  final int index;
  final String xLabel;
  final GbChartDatum primaryDatum;
  final List<GbChartDatum> matchedData;
  final double normalizedX;
  final Offset anchorOffset;
}

class GbChartDatum {
  const GbChartDatum({
    required this.label,
    required this.value,
    this.color,
    this.series,
    this.markType,
    this.yStart,
    this.annotation,
  });

  final String label;
  final double value;
  final Color? color;
  final String? series;
  final GbChartMarkType? markType;
  final double? yStart;
  final String? annotation;
}

class GbMiniChartView extends StatefulWidget {
  const GbMiniChartView({
    super.key,
    required this.data,
    this.kind = 'bar',
    this.title,
    this.height = 170.0,
    this.accent,
    this.ruleValue,
    this.ruleLabel,
    this.rules = const <GbChartRuleMark>[],
    this.chartXAxis = const GbChartAxisConfig(),
    this.chartYAxis = const GbChartAxisConfig(),
    this.chartLegend = GbChartLegendPosition.hidden,
    this.chartXScale,
    this.chartYScale,
    this.chartForegroundStyleScale = const <String, Color>{},
    this.onSelect,
    this.chartXSelection,
    this.chartOverlay,
    this.innerRadiusRatio = 0.56,
    this.angularInset = 1.5,
  });

  final List<GbChartDatum> data;

  /// `bar` | `line` | `area` | `pie` | `donut` | `point` | `composed` | `sector`
  final String kind;
  final String? title;
  final double height;
  final Color? accent;
  final double? ruleValue;
  final String? ruleLabel;
  final List<GbChartRuleMark> rules;
  final GbChartAxisConfig chartXAxis;
  final GbChartAxisConfig chartYAxis;
  final GbChartLegendPosition chartLegend;
  final GbChartScaleDomain? chartXScale;
  final GbChartScaleDomain? chartYScale;
  final Map<String, Color> chartForegroundStyleScale;
  final void Function(int? index, GbChartDatum? datum)? onSelect;
  final void Function(String? xLabel)? chartXSelection;
  final Widget Function(BuildContext context, GbChartSelection? selection)? chartOverlay;
  final double innerRadiusRatio;
  final double angularInset;

  static const List<Color> _palette = [
    Color(0xFF007AFF),
    Color(0xFF34C759),
    Color(0xFFFF9500),
    Color(0xFFAF52DE),
    Color(0xFFFF2D55),
    Color(0xFF32ADE6),
    Color(0xFFFF3B30),
  ];

  @override
  State<GbMiniChartView> createState() => _GbMiniChartViewState();
}

class _GbMiniChartViewState extends State<GbMiniChartView> {
  int? _selectedIdx;
  bool _isScrubbing = false;

  String _fmt(double v) {
    final custom = widget.chartYAxis.valueFormatter;
    if (custom != null) return custom(v);
    return v == v.roundToDouble() ? '${v.round()}' : v.toStringAsFixed(1);
  }

  String _fmtX(String label) {
    final custom = widget.chartXAxis.labelFormatter;
    return custom != null ? custom(label) : label;
  }

  List<String> _resolveCategories() {
    final explicit = widget.chartXScale?.categories;
    if (explicit != null && explicit.isNotEmpty) return explicit;
    final seen = <String>{};
    final out = <String>[];
    for (final d in widget.data) {
      if (d.markType == GbChartMarkType.rule) continue;
      if (seen.add(d.label)) out.add(d.label);
    }
    return out;
  }

  List<String> _resolveSeriesOrder() {
    final seen = <String>{};
    final out = <String>[];
    for (final d in widget.data) {
      if (d.markType == GbChartMarkType.rule) continue;
      final key = (d.series != null && d.series!.trim().isNotEmpty)
          ? d.series!.trim()
          : '';
      if (key.isNotEmpty && seen.add(key)) out.add(key);
    }
    return out;
  }

  Color _resolveSeriesColor(String? series, Color? datumColor, int fallbackIdx, Color baseColor) {
    if (series != null && widget.chartForegroundStyleScale.containsKey(series)) {
      return widget.chartForegroundStyleScale[series]!;
    }
    if (datumColor != null) return datumColor;
    if (series != null && series.isNotEmpty) {
      return GbMiniChartView._palette[fallbackIdx % GbMiniChartView._palette.length];
    }
    return baseColor;
  }

  Color _resolveDatumColor(GbChartDatum d, int idx, List<String> seriesOrder, Color baseColor) {
    if (d.series != null && widget.chartForegroundStyleScale.containsKey(d.series)) {
      return widget.chartForegroundStyleScale[d.series]!;
    }
    if (widget.chartForegroundStyleScale.containsKey(d.label)) {
      return widget.chartForegroundStyleScale[d.label]!;
    }
    if (d.color != null) return d.color!;
    if (d.series != null && d.series!.isNotEmpty) {
      final sIdx = seriesOrder.indexOf(d.series!.trim());
      return GbMiniChartView._palette[(sIdx >= 0 ? sIdx : idx) % GbMiniChartView._palette.length];
    }
    return baseColor;
  }

  List<GbChartRuleMark> _effectiveRules() {
    final out = <GbChartRuleMark>[
      ...widget.rules,
      for (final d in widget.data)
        if (d.markType == GbChartMarkType.rule)
          GbChartRuleMark(
            y: d.value,
            label: d.annotation ?? (d.label.isNotEmpty ? d.label : null),
            color: d.color,
          ),
    ];
    if (widget.ruleValue != null) {
      out.add(
        GbChartRuleMark(
          y: widget.ruleValue,
          label: widget.ruleLabel,
        ),
      );
    }
    return out;
  }

  GbChartSelection? _buildSelection(
    int? activeIdx,
    List<String> categories,
    List<GbChartDatum> plotData, {
    double plotWidth = 240.0,
    double plotHeight = 140.0,
  }) {
    if (activeIdx == null || categories.isEmpty) return null;
    if (activeIdx < 0 || activeIdx >= categories.length) return null;
    final xLabel = categories[activeIdx];
    final matched = [
      for (final d in plotData)
        if (d.label == xLabel) d,
    ];
    final primary = matched.isNotEmpty
        ? matched.first
        : (activeIdx < plotData.length ? plotData[activeIdx] : plotData.first);
    final normX = categories.length <= 1
        ? 0.5
        : (activeIdx / (categories.length - 1)).clamp(0.0, 1.0);
    return GbChartSelection(
      index: activeIdx,
      xLabel: xLabel,
      primaryDatum: primary,
      matchedData: matched.isNotEmpty ? matched : <GbChartDatum>[primary],
      normalizedX: normX,
      anchorOffset: Offset(normX * plotWidth, plotHeight * 0.2),
    );
  }

  void _setSelected(int? idx, List<String> categories, List<GbChartDatum> plotData, {bool toggle = false}) {
    final nextIdx = (toggle && _selectedIdx == idx) ? null : idx;
    if (nextIdx == _selectedIdx && !toggle) return;
    HapticFeedback.selectionClick();
    setState(() => _selectedIdx = nextIdx);
    if (nextIdx == null || nextIdx < 0 || nextIdx >= categories.length) {
      widget.onSelect?.call(null, null);
      widget.chartXSelection?.call(null);
      return;
    }
    final sel = _buildSelection(nextIdx, categories, plotData);
    widget.onSelect?.call(nextIdx, sel?.primaryDatum);
    widget.chartXSelection?.call(sel?.xLabel);
  }

  Widget _buildLegendRow(
    GrassBagIos27Style style,
    List<String> seriesOrder,
    List<GbChartDatum> plotData,
    Color baseColor,
  ) {
    final entries = <({String label, Color color, GbChartMarkType? mark})>[];
    if (seriesOrder.isNotEmpty) {
      for (var i = 0; i < seriesOrder.length; i++) {
        final s = seriesOrder[i];
        GbChartDatum? sample;
        for (final d in plotData) {
          if (d.series?.trim() == s) {
            sample = d;
            break;
          }
        }
        entries.add((
          label: s,
          color: _resolveSeriesColor(s, sample?.color, i, baseColor),
          mark: sample?.markType,
        ));
      }
    } else if (widget.chartForegroundStyleScale.isNotEmpty) {
      for (final e in widget.chartForegroundStyleScale.entries) {
        entries.add((label: e.key, color: e.value, mark: null));
      }
    } else {
      for (var i = 0; i < plotData.length && i < 6; i++) {
        entries.add((
          label: plotData[i].label,
          color: plotData[i].color ??
              GbMiniChartView._palette[i % GbMiniChartView._palette.length],
          mark: plotData[i].markType,
        ));
      }
    }
    if (entries.isEmpty) return const SizedBox.shrink();
    return Wrap(
      key: const ValueKey('gb-chart-legend'),
      spacing: 14,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final entry in entries)
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (entry.mark == GbChartMarkType.line ||
                  entry.mark == GbChartMarkType.area)
                Container(
                  width: 10,
                  height: 2.5,
                  decoration: BoxDecoration(
                    color: entry.color,
                    borderRadius: BorderRadius.circular(2),
                  ),
                )
              else if (entry.mark == GbChartMarkType.bar)
                Container(
                  width: 6,
                  height: 9,
                  decoration: BoxDecoration(
                    color: entry.color,
                    borderRadius: BorderRadius.circular(2),
                  ),
                )
              else
                Container(
                  width: 6.5,
                  height: 6.5,
                  decoration: BoxDecoration(
                    color: entry.color,
                    shape: BoxShape.circle,
                  ),
                ),
              const SizedBox(width: 5),
              Text(
                entry.label,
                style: style.textStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  letterSpacing: -0.1,
                  color: style.isDark
                      ? const Color(0xFF98989D)
                      : const Color(0xFF6E6E73),
                ),
              ),
            ],
          ),
      ],
    );
  }

  Widget _buildCrosshairTooltip(
    BuildContext context,
    GrassBagIos27Style style,
    GbChartSelection sel,
    List<String> seriesOrder,
    Color baseColor,
    double maxWidth,
    double centerPx,
  ) {
    final shellTheme = resolveMiniAppShellTheme(context);
    final tooltipTier = resolveMiniAppFloatingGlassTier(
      shellTheme,
      tier: resolveAmbientGlassTier(context),
    );
    final items = sel.matchedData.take(3).toList();
    final content = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < items.length; i++) ...[
          if (i > 0)
            Container(
              width: 0.5,
              height: 22,
              margin: const EdgeInsets.symmetric(horizontal: 9),
              color: shellTheme.colors.border,
            ),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 5.5,
                    height: 5.5,
                    decoration: BoxDecoration(
                      color: _resolveDatumColor(
                        items[i],
                        sel.index,
                        seriesOrder,
                        baseColor,
                      ),
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    (items[i].series != null && items[i].series!.isNotEmpty)
                        ? items[i].series!
                        : _fmtX(sel.xLabel),
                    style: style.textStyle(
                      fontSize: 9.5,
                      fontWeight: FontWeight.w500,
                      letterSpacing: -0.05,
                      color: shellTheme.colors.textSecondary,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 1),
              Text(
                _fmt(items[i].value),
                style: style.textStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.25,
                  height: 1.08,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: shellTheme.colors.text,
                ),
              ),
            ],
          ),
        ],
      ],
    );

    final approxW = (items.length * 64.0 + 22.0).clamp(96.0, maxWidth - 8.0);
    final rawLeft = centerPx - approxW / 2;
    final clampedLeft = rawLeft
        .clamp(0.0, math.max(0.0, maxWidth - approxW))
        .toDouble();

    return Positioned(
      left: clampedLeft,
      top: 0,
      child: IgnorePointer(
        child: ScriptingIos27GlassSurface(
          key: const ValueKey('gb-chart-crosshair-tooltip'),
          theme: shellTheme,
          tier: tooltipTier,
          borderRadius: BorderRadius.circular(
            style.scaleRadius(11, min: 8, max: 14),
          ),
          blurSigma: 20.0,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5.5),
          clearGlass: true,
          elevatedShadow: false,
          child: content,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final data = widget.data;
    if (data.isEmpty) return const SizedBox.shrink();
    final plotData = [
      for (final d in data)
        if (d.markType != GbChartMarkType.rule) d,
    ];
    if (plotData.isEmpty) return const SizedBox.shrink();

    final baseColor = widget.accent ?? style.primary;
    final normKind = widget.kind.trim().toLowerCase();
    final isPieOrDonut =
        normKind == 'pie' || normKind == 'donut' || normKind == 'sector';
    final categories = _resolveCategories();
    final seriesOrder = _resolveSeriesOrder();
    final rules = _effectiveRules();

    final hasMixedMarks = plotData.any((d) => d.markType != null) ||
        seriesOrder.length > 1 ||
        normKind == 'composed' ||
        normKind == 'mixed';

    final maxSlot = isPieOrDonut ? plotData.length : categories.length;
    final activeIdx =
        (_selectedIdx != null && _selectedIdx! >= 0 && _selectedIdx! < maxSlot)
            ? _selectedIdx
            : null;
    final totalSum = plotData.fold<double>(0.0, (sum, d) => sum + d.value.abs());
    final inCard = GbGroupedCardScope.isInside(context);
    final defaultFontFamily =
        style.fontFamily ?? DefaultTextStyle.of(context).style.fontFamily;
    final activeSelection = isPieOrDonut
        ? (activeIdx != null
            ? GbChartSelection(
                index: activeIdx,
                xLabel: plotData[activeIdx].label,
                primaryDatum: plotData[activeIdx],
                matchedData: [plotData[activeIdx]],
                normalizedX: plotData.length <= 1
                    ? 0.5
                    : activeIdx / (plotData.length - 1),
              )
            : null)
        : _buildSelection(activeIdx, categories, plotData);

    final showTopLegend = widget.chartLegend == GbChartLegendPosition.top;
    final showBottomLegend = widget.chartLegend == GbChartLegendPosition.bottom;
    final primaryTextColor =
        style.isDark ? Colors.white : const Color(0xFF1C1C1E);
    final secondaryTextColor =
        style.isDark ? const Color(0xFFA1A1A6) : const Color(0xFF6E6E73);
    final hasBarsInSeries = plotData.any(
      (d) =>
          d.markType == GbChartMarkType.bar ||
          (d.markType == null && normKind == 'bar'),
    );

    // Resolve Apple Health KPI headline value + concise subtitle
    String? kpiValueText;
    String? kpiMetaText;
    if (!isPieOrDonut && plotData.isNotEmpty) {
      if (activeSelection != null) {
        kpiValueText = _fmt(activeSelection.primaryDatum.value);
        final extraPoint = activeSelection.matchedData
            .where((d) =>
                d.markType == GbChartMarkType.point ||
                d.value > activeSelection.primaryDatum.value)
            .fold<GbChartDatum?>(
              null,
              (best, cur) =>
                  best == null || cur.value > best.value ? cur : best,
            );
        if (extraPoint != null &&
            extraPoint != activeSelection.primaryDatum) {
          final extraTag = (extraPoint.series != null &&
                  extraPoint.series!.isNotEmpty)
              ? extraPoint.series!
              : '峰值';
          kpiMetaText =
              '${_fmtX(activeSelection.xLabel)} · $extraTag ${_fmt(extraPoint.value)}';
        } else {
          kpiMetaText = _fmtX(activeSelection.xLabel);
        }
      } else {
        final primarySeries =
            seriesOrder.isNotEmpty ? seriesOrder.first : null;
        final candidates = primarySeries != null
            ? [
                for (final d in plotData)
                  if (d.series?.trim() == primarySeries) d,
              ]
            : plotData;
        final latest = candidates.isNotEmpty ? candidates.last : plotData.last;
        final peak = plotData.reduce((a, b) => a.value >= b.value ? a : b);
        kpiValueText = _fmt(latest.value);
        kpiMetaText = (peak.value > latest.value)
            ? '${_fmtX(latest.label)} · 峰值 ${_fmt(peak.value)}'
            : '${_fmtX(latest.label)} · 当前';
      }
    }

    final chartBody = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if ((widget.title != null && widget.title!.isNotEmpty) ||
            kpiValueText != null ||
            (isPieOrDonut && activeSelection != null)) ...[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (widget.title != null && widget.title!.isNotEmpty)
                      Text(
                        widget.title!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: style.textStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w500,
                          letterSpacing: -0.1,
                          color: secondaryTextColor,
                        ),
                      ),
                    if (kpiValueText != null) ...[
                      const SizedBox(height: 2),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.baseline,
                        textBaseline: TextBaseline.alphabetic,
                        children: [
                          Text(
                            kpiValueText,
                            style: style.textStyle(
                              fontSize: 27,
                              fontWeight: FontWeight.w700,
                              letterSpacing: -0.8,
                              height: 1.08,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                              color: primaryTextColor,
                            ),
                          ),
                          if (kpiMetaText != null &&
                              kpiMetaText.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(
                                kpiMetaText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: style.textStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  letterSpacing: -0.1,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                  color: secondaryTextColor,
                                ),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ],
                ),
              ),
              if (isPieOrDonut && activeSelection != null && totalSum > 0)
                Text(
                  '${_fmtX(activeSelection.primaryDatum.label)} ${(activeSelection.primaryDatum.value.abs() / totalSum * 100).toStringAsFixed(0)}%',
                  style: style.textStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: _resolveDatumColor(
                      activeSelection.primaryDatum,
                      activeSelection.index,
                      seriesOrder,
                      baseColor,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
        ],
        if (showTopLegend) ...[
          _buildLegendRow(style, seriesOrder, plotData, baseColor),
          const SizedBox(height: 8),
        ],
        if (isPieOrDonut)
          Row(
            children: [
              SizedBox(
                width: math.min(widget.height, 144.0),
                height: math.min(widget.height, 144.0),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapUp: (details) {
                    if (totalSum <= 0) return;
                    final dSize = math.min(widget.height, 144.0);
                    final center = Offset(dSize / 2, dSize / 2);
                    final delta = details.localPosition - center;
                    var angle = math.atan2(delta.dy, delta.dx) + math.pi / 2;
                    if (angle < 0) angle += math.pi * 2;
                    var acc = 0.0;
                    for (var i = 0; i < plotData.length; i++) {
                      final sweep = (plotData[i].value.abs() / totalSum) * math.pi * 2;
                      if (angle >= acc && angle <= acc + sweep) {
                        _setSelected(i, [for (final d in plotData) d.label], plotData, toggle: true);
                        return;
                      }
                      acc += sweep;
                    }
                  },
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Positioned.fill(
                        child: CustomPaint(
                          painter: _PieChartPainter(
                            data: plotData,
                            palette: GbMiniChartView._palette,
                            colorScale: widget.chartForegroundStyleScale,
                            donut: normKind == 'donut' ||
                                (normKind == 'sector' && widget.innerRadiusRatio > 0.05),
                            innerRadiusRatio: widget.innerRadiusRatio.clamp(0.0, 0.85),
                            angularInset: widget.angularInset.clamp(0.0, 8.0),
                            holeColor: style.surfaceSolid,
                            selectedIndex: activeIdx,
                          ),
                        ),
                      ),
                      if (normKind == 'donut' ||
                          (normKind == 'sector' && widget.innerRadiusRatio > 0.05))
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                activeIdx != null
                                    ? _fmt(plotData[activeIdx].value)
                                    : _fmt(totalSum),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: style.textStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.3,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                  color: activeIdx != null
                                      ? _resolveDatumColor(
                                          plotData[activeIdx],
                                          activeIdx,
                                          seriesOrder,
                                          GbMiniChartView._palette[
                                              activeIdx % GbMiniChartView._palette.length],
                                        )
                                      : style.text,
                                ),
                              ),
                              Text(
                                activeIdx != null
                                    ? _fmtX(plotData[activeIdx].label)
                                    : '总计',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: style.textStyle(
                                  fontSize: 9.5,
                                  color: style.textMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < plotData.length; i++)
                      MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () => _setSelected(
                            i,
                            [for (final d in plotData) d.label],
                            plotData,
                            toggle: true,
                          ),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 140),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 3.5,
                            ),
                            decoration: BoxDecoration(
                              color: activeIdx == i
                                  ? style.surfaceSecondary
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Row(
                              children: [
                                Container(
                                  width: activeIdx == i ? 10 : 8.5,
                                  height: activeIdx == i ? 10 : 8.5,
                                  decoration: BoxDecoration(
                                    color: _resolveDatumColor(
                                      plotData[i],
                                      i,
                                      seriesOrder,
                                      GbMiniChartView._palette[
                                          i % GbMiniChartView._palette.length],
                                    ),
                                    shape: BoxShape.circle,
                                  ),
                                ),
                                const SizedBox(width: 7),
                                Expanded(
                                  child: Text(
                                    _fmtX(plotData[i].label),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: style.textStyle(
                                      fontSize: 12,
                                      fontWeight: activeIdx == i
                                          ? FontWeight.w600
                                          : FontWeight.w400,
                                      color: activeIdx == i
                                          ? style.text
                                          : style.textSecondary,
                                    ),
                                  ),
                                ),
                                Text(
                                  _fmt(plotData[i].value),
                                  style: style.textStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                    color: style.text,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          )
        else if (hasMixedMarks ||
            normKind == 'line' ||
            normKind == 'area' ||
            normKind == 'point') ...[
          LayoutBuilder(
            builder: (ctx, box) {
              final chartH = math.max(
                104.0,
                widget.height - (widget.chartXAxis.visible ? 26.0 : 4.0),
              );
              final rightAxisGutter = widget.chartYAxis.visible ? 36.0 : 4.0;
              const padLeft = 4.0;
              final plotW = math.max(24.0, box.maxWidth - padLeft - rightAxisGutter);
              final hasTooltipSpace = activeSelection != null;
              final plotTop = hasTooltipSpace ? 56.0 : 12.0;

              double slotCenterPx(int idx) {
                if (categories.length <= 1) return padLeft + plotW / 2;
                if (hasBarsInSeries) {
                  return padLeft +
                      ((idx + 0.5) / categories.length) * plotW;
                }
                return padLeft + (idx / (categories.length - 1)) * plotW;
              }

              void selectAtDx(double dx, {bool toggle = false}) {
                if (categories.isEmpty) return;
                if (categories.length <= 1) {
                  _setSelected(0, categories, plotData, toggle: toggle);
                  return;
                }
                final frac = ((dx - padLeft) / plotW).clamp(0.0, 1.0);
                final idx = hasBarsInSeries
                    ? (frac * categories.length)
                        .floor()
                        .clamp(0, categories.length - 1)
                    : (frac * (categories.length - 1))
                        .round()
                        .clamp(0, categories.length - 1);
                _setSelected(idx, categories, plotData, toggle: toggle);
              }

              final currentSelLocal = _buildSelection(
                activeIdx,
                categories,
                plotData,
                plotWidth: plotW,
                plotHeight: chartH,
              );

              return GestureDetector(
                key: const ValueKey('gb-chart-interactive-surface'),
                behavior: HitTestBehavior.opaque,
                onTapUp: (details) => selectAtDx(details.localPosition.dx, toggle: true),
                onHorizontalDragStart: (details) {
                  _isScrubbing = true;
                  selectAtDx(details.localPosition.dx);
                },
                onHorizontalDragUpdate: (details) => selectAtDx(details.localPosition.dx),
                onHorizontalDragEnd: (_) => _isScrubbing = false,
                onLongPressStart: (details) {
                  _isScrubbing = true;
                  selectAtDx(details.localPosition.dx);
                },
                onLongPressMoveUpdate: (details) => selectAtDx(details.localPosition.dx),
                onLongPressEnd: (_) => _isScrubbing = false,
                child: SizedBox(
                  height: chartH,
                  width: double.infinity,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(
                        child: CustomPaint(
                          painter: _SeriesChartPainter(
                            data: plotData,
                            categories: categories,
                            seriesOrder: seriesOrder,
                            colorScale: widget.chartForegroundStyleScale,
                            color: baseColor,
                            isDark: style.isDark,
                            gridColor: widget.chartYAxis.gridColor ??
                                (style.isDark
                                    ? Colors.white.withValues(alpha: 0.14)
                                    : Colors.black.withValues(alpha: 0.11)),
                            axisLabelColor: secondaryTextColor,
                            fontFamily: defaultFontFamily,
                            ruleColor: style.warn,
                            kind: hasMixedMarks ? 'composed' : normKind,
                            selectedIndex: activeIdx,
                            rules: rules,
                            xAxis: widget.chartXAxis,
                            yAxis: widget.chartYAxis,
                            yScale: widget.chartYScale,
                            padTop: plotTop,
                            padLeft: padLeft,
                          ),
                        ),
                      ),
                      if (currentSelLocal != null)
                        _buildCrosshairTooltip(
                          ctx,
                          style,
                          currentSelLocal,
                          seriesOrder,
                          baseColor,
                          box.maxWidth,
                          slotCenterPx(currentSelLocal.index),
                        ),
                      if (widget.chartOverlay != null)
                        Positioned.fill(
                          child: IgnorePointer(
                            child: widget.chartOverlay!(ctx, currentSelLocal),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
          if (widget.chartXAxis.visible) ...[
            const SizedBox(height: 6),
            Padding(
              key: const ValueKey('gb-chart-x-axis'),
              padding: EdgeInsets.only(
                left: 4.0,
                right: widget.chartYAxis.visible ? 36.0 : 4.0,
              ),
              child: Row(
                mainAxisAlignment: hasBarsInSeries
                    ? MainAxisAlignment.spaceAround
                    : MainAxisAlignment.spaceBetween,
                children: [
                  for (var i = 0; i < categories.length && i < 8; i++)
                    hasBarsInSeries
                        ? Expanded(
                            child: Text(
                              _fmtX(categories[i]),
                              textAlign: TextAlign.center,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: style.textStyle(
                                fontSize: 10.5,
                                fontWeight: activeIdx == i
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                color: activeIdx == i
                                    ? primaryTextColor
                                    : secondaryTextColor,
                              ),
                            ),
                          )
                        : Flexible(
                            child: Text(
                              _fmtX(categories[i]),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: style.textStyle(
                                fontSize: 10.5,
                                fontWeight: activeIdx == i
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                color: activeIdx == i
                                    ? primaryTextColor
                                    : secondaryTextColor,
                              ),
                            ),
                          ),
                ],
              ),
            ),
          ],
        ] else
          SizedBox(
            height: widget.height,
            child: LayoutBuilder(
              builder: (ctx, box) {
                final maxDataVal = plotData
                    .map((d) => d.value.abs())
                    .fold<double>(0.0, math.max);
                var maxVal = widget.chartYScale?.max ?? maxDataVal;
                for (final r in rules) {
                  if (r.y != null) maxVal = math.max(maxVal, r.y!.abs());
                }
                final minVal = widget.chartYScale?.min ?? 0.0;
                final safeSpan = (maxVal - minVal).abs() < 1e-9 ? 1.0 : (maxVal - minVal);
                final bottomAxisReserve = widget.chartXAxis.visible ? 22.0 : 4.0;
                final barAreaHeight =
                    math.max(40.0, box.maxHeight - bottomAxisReserve - 18.0);
                final primaryRule = rules.where((r) => r.y != null).firstOrNull;
                final ruleBottomOffset = primaryRule != null
                    ? bottomAxisReserve +
                        (((primaryRule.y! - minVal) / safeSpan).clamp(0.0, 1.0) *
                            barAreaHeight)
                    : null;

                void selectBarAtDx(double dx, {bool toggle = false}) {
                  if (plotData.isEmpty) return;
                  final idx = ((dx / math.max(1.0, box.maxWidth)) * plotData.length)
                      .floor()
                      .clamp(0, plotData.length - 1);
                  _setSelected(idx, categories, plotData, toggle: toggle);
                }

                final currentSel = _buildSelection(
                  activeIdx,
                  categories,
                  plotData,
                  plotWidth: box.maxWidth,
                  plotHeight: box.maxHeight,
                );

                return GestureDetector(
                  key: const ValueKey('gb-chart-interactive-surface'),
                  behavior: HitTestBehavior.opaque,
                  onHorizontalDragStart: (details) {
                    _isScrubbing = true;
                    selectBarAtDx(details.localPosition.dx);
                  },
                  onHorizontalDragUpdate: (details) =>
                      selectBarAtDx(details.localPosition.dx),
                  onHorizontalDragEnd: (_) => _isScrubbing = false,
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      if (widget.chartYAxis.visible && widget.chartYAxis.showGridLines)
                        Positioned.fill(
                          bottom: bottomAxisReserve,
                          top: 18,
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              for (var g = 0; g < math.max(2, widget.chartYAxis.tickCount); g++)
                                Divider(
                                  height: 1,
                                  thickness: 0.5,
                                  color: (widget.chartYAxis.gridColor ?? style.border)
                                      .withValues(alpha: 0.65),
                                ),
                            ],
                          ),
                        ),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          for (var i = 0; i < plotData.length; i++)
                            Expanded(
                              child: MouseRegion(
                                cursor: SystemMouseCursors.click,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () => _setSelected(
                                    i,
                                    categories,
                                    plotData,
                                    toggle: true,
                                  ),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 4),
                                    child: Column(
                                      mainAxisAlignment: MainAxisAlignment.end,
                                      children: [
                                        Text(
                                          _fmt(plotData[i].value),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: style.textStyle(
                                            fontSize: 10.5,
                                            fontWeight: activeIdx == i
                                                ? FontWeight.w800
                                                : FontWeight.w600,
                                            fontFeatures: const [
                                              FontFeature.tabularFigures(),
                                            ],
                                            color: activeIdx == i
                                                ? _resolveDatumColor(
                                                    plotData[i],
                                                    i,
                                                    seriesOrder,
                                                    baseColor,
                                                  )
                                                : style.textSecondary,
                                          ),
                                        ),
                                        const SizedBox(height: 4),
                                        Expanded(
                                          child: Align(
                                            alignment: Alignment.bottomCenter,
                                            child: TweenAnimationBuilder<double>(
                                              tween: Tween<double>(
                                                end: ((plotData[i].value - minVal) /
                                                        safeSpan)
                                                    .clamp(0.06, 1.0),
                                              ),
                                              duration: const Duration(milliseconds: 280),
                                              curve: Curves.easeOutCubic,
                                              builder: (_, animH, __) {
                                                final barColor = _resolveDatumColor(
                                                  plotData[i],
                                                  i,
                                                  seriesOrder,
                                                  baseColor,
                                                );
                                                final dimmed =
                                                    activeIdx != null && activeIdx != i;
                                                return FractionallySizedBox(
                                                  heightFactor: animH,
                                                  widthFactor: activeIdx == i ? 0.80 : 0.72,
                                                  child: AnimatedOpacity(
                                                    duration:
                                                        const Duration(milliseconds: 140),
                                                    opacity: dimmed ? 0.42 : 1.0,
                                                    child: DecoratedBox(
                                                      decoration: BoxDecoration(
                                                        gradient: LinearGradient(
                                                          begin: Alignment.topCenter,
                                                          end: Alignment.bottomCenter,
                                                          colors: [
                                                            Color.lerp(
                                                              barColor,
                                                              Colors.white,
                                                              0.14,
                                                            )!,
                                                            barColor,
                                                          ],
                                                        ),
                                                        borderRadius: BorderRadius.vertical(
                                                          top: Radius.circular(
                                                            style.scaleRadius(
                                                              6.5,
                                                              min: 3.0,
                                                              max: 10.0,
                                                            ),
                                                          ),
                                                          bottom:
                                                              const Radius.circular(2.5),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                );
                                              },
                                            ),
                                          ),
                                        ),
                                        if (widget.chartXAxis.visible) ...[
                                          const SizedBox(height: 6),
                                          Text(
                                            _fmtX(plotData[i].label),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: style.textStyle(
                                              fontSize: 10.5,
                                              fontWeight: activeIdx == i
                                                  ? FontWeight.w700
                                                  : FontWeight.w400,
                                              color: activeIdx == i
                                                  ? style.text
                                                  : style.textMuted,
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                      if (ruleBottomOffset != null)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: ruleBottomOffset.clamp(
                            bottomAxisReserve,
                            math.max(bottomAxisReserve, box.maxHeight - 18.0),
                          ),
                          child: IgnorePointer(
                            child: Row(
                              children: [
                                Expanded(
                                  child: Container(
                                    height: primaryRule?.strokeWidth ?? 1.3,
                                    color: (primaryRule?.color ?? style.warn)
                                        .withValues(alpha: 0.85),
                                  ),
                                ),
                                if (primaryRule?.label != null &&
                                    primaryRule!.label!.isNotEmpty)
                                  Container(
                                    key: const ValueKey('gb-chart-rule-label-badge'),
                                    margin: const EdgeInsets.only(left: 4),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 1.5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: Color.alphaBlend(
                                        (primaryRule.color ?? style.warn).withValues(
                                          alpha: style.highContrast
                                              ? (style.isDark ? 0.28 : 0.20)
                                              : (style.isDark ? 0.22 : 0.14),
                                        ),
                                        style.surfaceSolid,
                                      ),
                                      borderRadius: BorderRadius.circular(6),
                                      border: style.highContrast
                                          ? Border.all(
                                              color: primaryRule.color ?? style.warn,
                                              width: 1.0,
                                            )
                                          : null,
                                    ),
                                    child: Text(
                                      primaryRule.label!,
                                      style: style.textStyle(
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w700,
                                        color: primaryRule.color ?? style.warn,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      if (currentSel != null && _isScrubbing)
                        _buildCrosshairTooltip(
                          ctx,
                          style,
                          currentSel,
                          seriesOrder,
                          baseColor,
                          box.maxWidth,
                          ((currentSel.index + 0.5) /
                                  math.max(1, plotData.length)) *
                              box.maxWidth,
                        ),
                      if (widget.chartOverlay != null)
                        Positioned.fill(
                          child: IgnorePointer(
                            child: widget.chartOverlay!(ctx, currentSel),
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
        if (showBottomLegend) ...[
          const SizedBox(height: 10),
          _buildLegendRow(style, seriesOrder, plotData, baseColor),
        ],
      ],
    );

    if (inCard) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: chartBody,
      );
    }
    return GrassBagNeutralGlassCard(
      borderRadius: style.scaleRadius(22),
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      backgroundColor: style.isDark ? const Color(0xFF1C1C1E) : Colors.white,
      borderColor: style.isDark
          ? Colors.white.withValues(alpha: 0.08)
          : Colors.black.withValues(alpha: 0.06),
      borderWidth: 0.5,
      child: chartBody,
    );
  }
}

class _SeriesChartPainter extends CustomPainter {
  const _SeriesChartPainter({
    required this.data,
    required this.categories,
    required this.seriesOrder,
    required this.colorScale,
    required this.color,
    required this.isDark,
    required this.gridColor,
    required this.axisLabelColor,
    this.fontFamily,
    required this.ruleColor,
    required this.kind,
    this.selectedIndex,
    this.rules = const <GbChartRuleMark>[],
    this.xAxis = const GbChartAxisConfig(),
    this.yAxis = const GbChartAxisConfig(),
    this.yScale,
    this.padTop = 12.0,
    this.padLeft = 4.0,
  });

  final List<GbChartDatum> data;
  final List<String> categories;
  final List<String> seriesOrder;
  final Map<String, Color> colorScale;
  final Color color;
  final bool isDark;
  final Color gridColor;
  final Color axisLabelColor;
  final String? fontFamily;
  final Color ruleColor;
  final String kind;
  final int? selectedIndex;
  final List<GbChartRuleMark> rules;
  final GbChartAxisConfig xAxis;
  final GbChartAxisConfig yAxis;
  final GbChartScaleDomain? yScale;
  final double padTop;
  final double padLeft;

  Color _resolveColor(GbChartDatum d, int seriesIdx) {
    if (d.series != null && colorScale.containsKey(d.series)) {
      return colorScale[d.series]!;
    }
    if (colorScale.containsKey(d.label)) return colorScale[d.label]!;
    if (d.color != null) return d.color!;
    if (seriesOrder.length > 1) {
      return GbMiniChartView._palette[seriesIdx % GbMiniChartView._palette.length];
    }
    return color;
  }

  GbChartMarkType _effectiveMark(GbChartDatum d) {
    if (d.markType != null) return d.markType!;
    return switch (kind) {
      'bar' => GbChartMarkType.bar,
      'area' => GbChartMarkType.area,
      'point' => GbChartMarkType.point,
      _ => GbChartMarkType.line,
    };
  }

  /// Computes crisp, human-friendly Apple Health Y-axis ticks (e.g. `0, 50, 100`).
  ({double min, double max, List<double> ticks}) _computeNiceTicks({
    required double rawMin,
    required double rawMax,
    required double dataMax,
    required int requestedCount,
  }) {
    final safeSpan = (rawMax - rawMin).abs() < 1e-9 ? 1.0 : (rawMax - rawMin);
    if (rawMin == 0.0 && rawMax >= 90.0 && rawMax <= 115.0 && dataMax <= 100.0) {
      return (min: 0.0, max: 100.0, ticks: const [0.0, 50.0, 100.0]);
    }
    final intervals = requestedCount.clamp(2, 5) - 1;
    final roughStep = safeSpan / intervals;
    final exp = (math.log(roughStep) / math.ln10).floor();
    final mag = math.pow(10.0, exp).toDouble();
    final norm = roughStep / mag;
    double stepMult;
    if (norm <= 1.0) {
      stepMult = 1.0;
    } else if (norm <= 2.0) {
      stepMult = 2.0;
    } else if (norm <= 2.5) {
      stepMult = 2.5;
    } else if (norm <= 4.0) {
      stepMult = 4.0;
    } else if (norm <= 5.0) {
      stepMult = 5.0;
    } else {
      stepMult = 10.0;
    }
    final step = stepMult * mag;
    final axisMin = (rawMin / step).floor() * step;
    final axisMax = (rawMax / step).ceil() * step;
    final ticks = <double>[];
    for (var v = axisMin; v <= axisMax + step * 0.01; v += step) {
      ticks.add(v);
    }
    if (ticks.length > 5 && ticks.length.isOdd) {
      // Thin out to keep Apple-grade minimal gridlines (e.g. 0 / 50 / 100)
      return (
        min: ticks.first,
        max: ticks.last,
        ticks: [for (var i = 0; i < ticks.length; i += 2) ticks[i]],
      );
    }
    return (min: axisMin, max: math.max(axisMin + step, axisMax), ticks: ticks);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (data.isEmpty || categories.isEmpty || size.width <= 4 || size.height <= 4) {
      return;
    }

    final hasBars = data.any((d) => _effectiveMark(d) == GbChartMarkType.bar);
    final vals = <double>[
      for (final d in data) d.value,
      for (final d in data)
        if (d.yStart != null) d.yStart!,
      for (final r in rules)
        if (r.y != null) r.y!,
    ];
    final dataMax = vals.reduce(math.max);
    var rawMin = yScale?.min ?? vals.reduce(math.min);
    var rawMax = yScale?.max ?? dataMax;
    if (hasBars && yScale?.min == null && rawMin > 0) {
      rawMin = 0.0;
    }

    final niceScale = _computeNiceTicks(
      rawMin: rawMin,
      rawMax: rawMax,
      dataMax: dataMax,
      requestedCount: yAxis.tickCount,
    );
    final minV = niceScale.min;
    final maxV = niceScale.max;
    final range = (maxV - minV).abs() < 1e-9 ? 1.0 : (maxV - minV);

    const padBottom = 6.0;
    final rightAxisGutter = yAxis.visible ? 36.0 : 4.0;
    final usableH = math.max(16.0, size.height - padTop - padBottom);
    final plotW = math.max(24.0, size.width - padLeft - rightAxisGutter);

    double xForSlot(int slotIdx) {
      if (categories.length <= 1) return padLeft + plotW / 2;
      if (hasBars) {
        return padLeft + ((slotIdx + 0.5) / categories.length) * plotW;
      }
      return padLeft + (slotIdx / (categories.length - 1)) * plotW;
    }

    double yForVal(double v) {
      final norm = ((v - minV) / range).clamp(0.0, 1.0);
      return padTop + (1.0 - norm) * usableH;
    }

    // 1. Minimal Apple Health horizontal hairline dashed gridlines + trailing labels
    if (yAxis.visible) {
      final gridPaint = Paint()
        ..color = gridColor
        ..strokeWidth = 0.5;
      final rightEdge = padLeft + plotW;
      for (final tickVal in niceScale.ticks) {
        final y = yForVal(tickVal);
        if (yAxis.showGridLines) {
          final isBaseline = (tickVal - minV).abs() < 1e-6;
          if (yAxis.dashedGridLines && !isBaseline) {
            for (double x = padLeft; x < rightEdge; x += 6) {
              canvas.drawLine(
                Offset(x, y),
                Offset(math.min(x + 3.0, rightEdge), y),
                gridPaint,
              );
            }
          } else {
            canvas.drawLine(
              Offset(padLeft, y),
              Offset(rightEdge, y),
              isBaseline
                  ? (Paint()
                    ..color = gridColor.withValues(alpha: (gridColor.a * 1.4).clamp(0.0, 1.0))
                    ..strokeWidth = 0.6)
                  : gridPaint,
            );
          }
        }
        final tickText = yAxis.valueFormatter != null
            ? yAxis.valueFormatter!(tickVal)
            : (tickVal == tickVal.roundToDouble()
                ? '${tickVal.round()}'
                : tickVal.toStringAsFixed(1));
        final tp = TextPainter(
          text: TextSpan(
            text: tickText,
            style: TextStyle(
              fontFamily: fontFamily,
              fontSize: 9.5,
              fontWeight: FontWeight.w500,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: axisLabelColor,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(
          canvas,
          Offset(
            size.width - tp.width,
            (y - tp.height * 0.5).clamp(padTop - 6.0, size.height - tp.height),
          ),
        );
      }
    }

    // Group data by (series, markType) for clean multi-series layering
    final barGroups = <String, List<GbChartDatum>>{};
    final areaGroups = <String, List<GbChartDatum>>{};
    final lineGroups = <String, List<GbChartDatum>>{};
    final pointItems = <({GbChartDatum datum, int seriesIdx})>[];

    for (final d in data) {
      final sKey = (d.series != null && d.series!.trim().isNotEmpty)
          ? d.series!.trim()
          : '__default__';
      final sIdx = seriesOrder.indexOf(sKey);
      switch (_effectiveMark(d)) {
        case GbChartMarkType.bar:
          (barGroups[sKey] ??= <GbChartDatum>[]).add(d);
        case GbChartMarkType.area:
          (areaGroups[sKey] ??= <GbChartDatum>[]).add(d);
        case GbChartMarkType.line:
          (lineGroups[sKey] ??= <GbChartDatum>[]).add(d);
        case GbChartMarkType.point:
          pointItems.add((datum: d, seriesIdx: sIdx >= 0 ? sIdx : 0));
        case GbChartMarkType.rule || GbChartMarkType.sector:
          break;
      }
    }

    // 2. Render AreaMarks (subtle vertical fade + crisp stroke)
    var sCounter = 0;
    for (final entry in areaGroups.entries) {
      final pts = <Offset>[];
      final seriesIdx = seriesOrder.indexOf(entry.key);
      final effectiveIdx = seriesIdx >= 0 ? seriesIdx : sCounter++;
      final seriesColor = _resolveColor(entry.value.first, effectiveIdx);
      for (final d in entry.value) {
        final slot = categories.indexOf(d.label);
        if (slot < 0) continue;
        pts.add(Offset(xForSlot(slot), yForVal(d.value)));
      }
      if (pts.isEmpty) continue;
      final path = _buildSmoothPath(pts);
      if (pts.length >= 2) {
        final area = Path.from(path)
          ..lineTo(pts.last.dx, padTop + usableH)
          ..lineTo(pts.first.dx, padTop + usableH)
          ..close();
        final fillPaint = Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              seriesColor.withValues(alpha: isDark ? 0.16 : 0.12),
              seriesColor.withValues(alpha: 0.0),
            ],
          ).createShader(Rect.fromLTWH(0, padTop, size.width, usableH));
        canvas.drawPath(area, fillPaint);
      }
      canvas.drawPath(
        path,
        Paint()
          ..color = seriesColor.withValues(alpha: isDark ? 0.92 : 0.96)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..isAntiAlias = true,
      );
    }

    // 3. Render BarMarks (6pt top radius, refined vertical gradient, crisp active state)
    if (barGroups.isNotEmpty) {
      final groupKeys = barGroups.keys.toList();
      final slotW = plotW / math.max(1, categories.length);
      final totalBarBand = (slotW * 0.50).clamp(8.0, 28.0);
      final barW = (totalBarBand / groupKeys.length).clamp(6.0, 26.0);
      final totalGroupW = barW * groupKeys.length;
      final baseY = yForVal(minV < 0 && maxV > 0 ? 0.0 : minV);

      for (var gIdx = 0; gIdx < groupKeys.length; gIdx++) {
        final key = groupKeys[gIdx];
        final items = barGroups[key]!;
        final seriesIdx = seriesOrder.indexOf(key);
        for (final d in items) {
          final slot = categories.indexOf(d.label);
          if (slot < 0) continue;
          final cx = xForSlot(slot);
          final left = cx - totalGroupW / 2 + gIdx * barW + (groupKeys.length > 1 ? 1.0 : 0.0);
          final topY = yForVal(d.value);
          final bottomY = d.yStart != null ? yForVal(d.yStart!) : baseY;
          final rect = Rect.fromLTRB(
            left,
            math.min(topY, bottomY),
            left + math.max(4.0, barW - (groupKeys.length > 1 ? 2.0 : 0.0)),
            math.max(topY, bottomY),
          );
          final barColor = _resolveColor(d, seriesIdx >= 0 ? seriesIdx : gIdx);
          final isSelected = selectedIndex == slot;
          final dimmed = selectedIndex != null && !isSelected;

          final rrect = RRect.fromRectAndCorners(
            rect,
            topLeft: const Radius.circular(6.0),
            topRight: const Radius.circular(6.0),
            bottomLeft: const Radius.circular(1.5),
            bottomRight: const Radius.circular(1.5),
          );
          final paint = Paint()
            ..isAntiAlias = true
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: dimmed
                  ? [
                      barColor.withValues(alpha: isDark ? 0.28 : 0.26),
                      barColor.withValues(alpha: isDark ? 0.14 : 0.14),
                    ]
                  : [
                      isSelected
                          ? Color.lerp(barColor, Colors.white, isDark ? 0.16 : 0.08)!
                          : barColor.withValues(alpha: 0.90),
                      barColor.withValues(alpha: isSelected ? 0.94 : 0.72),
                    ],
            ).createShader(rect);
          canvas.drawRRect(rrect, paint);
        }
      }
    }

    // 4. Render LineMarks
    for (final entry in lineGroups.entries) {
      final pts = <Offset>[];
      final seriesIdx = seriesOrder.indexOf(entry.key);
      final effectiveIdx = seriesIdx >= 0 ? seriesIdx : sCounter++;
      final seriesColor = _resolveColor(entry.value.first, effectiveIdx);
      for (final d in entry.value) {
        final slot = categories.indexOf(d.label);
        if (slot < 0) continue;
        pts.add(Offset(xForSlot(slot), yForVal(d.value)));
      }
      if (pts.isEmpty) continue;
      final path = _buildSmoothPath(pts);
      canvas.drawPath(
        path,
        Paint()
          ..color = seriesColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2.0
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..isAntiAlias = true,
      );
      if (pts.length == 1) {
        canvas.drawCircle(pts.first, 3.6, Paint()..color = seriesColor);
      } else {
        canvas.drawCircle(pts.last, 3.2, Paint()..color = seriesColor);
      }
    }

    // 5. Render PointMarks (refined white-ringed jewel dots)
    for (final item in pointItems) {
      final slot = categories.indexOf(item.datum.label);
      if (slot < 0) continue;
      final pt = Offset(xForSlot(slot), yForVal(item.datum.value));
      final ptColor = _resolveColor(item.datum, item.seriesIdx);
      canvas.drawCircle(
        pt,
        5.0,
        Paint()..color = isDark ? const Color(0xFF1C1C1E) : Colors.white,
      );
      canvas.drawCircle(pt, 3.4, Paint()..color = ptColor);
    }

    // 6. Render RuleMarks (delicate dashed hairline + unobtrusive caption)
    final rightEdge = padLeft + plotW;
    for (final r in rules) {
      final rColor = (r.color ?? ruleColor).withValues(alpha: 0.72);
      final rPaint = Paint()
        ..color = rColor
        ..strokeWidth = 1.0;
      if (r.y != null) {
        final ry = yForVal(r.y!);
        if (r.dashed) {
          for (double x = padLeft; x < rightEdge; x += 7) {
            canvas.drawLine(
              Offset(x, ry),
              Offset(math.min(x + 3.5, rightEdge), ry),
              rPaint,
            );
          }
        } else {
          canvas.drawLine(Offset(padLeft, ry), Offset(rightEdge, ry), rPaint);
        }
        if (r.label != null && r.label!.isNotEmpty) {
          final tp = TextPainter(
            text: TextSpan(
              text: r.label,
              style: TextStyle(
                fontFamily: fontFamily,
                fontSize: 9.0,
                fontWeight: FontWeight.w600,
                color: rColor,
              ),
            ),
            textDirection: TextDirection.ltr,
          )..layout();
          tp.paint(
            canvas,
            Offset(
              padLeft + 2,
              (ry - tp.height - 2.5).clamp(padTop - 2.0, size.height - tp.height),
            ),
          );
        }
      }
      if (r.xIndex != null && r.xIndex! >= 0 && r.xIndex! < categories.length) {
        final rx = xForSlot(r.xIndex!);
        if (r.dashed) {
          for (double y = padTop; y < padTop + usableH; y += 6) {
            canvas.drawLine(
              Offset(rx, y),
              Offset(rx, math.min(y + 3.0, padTop + usableH)),
              rPaint,
            );
          }
        } else {
          canvas.drawLine(Offset(rx, padTop), Offset(rx, padTop + usableH), rPaint);
        }
      }
    }

    // 7. Vertical crosshair hairline connecting popover cleanly down to baseline
    if (selectedIndex != null &&
        selectedIndex! >= 0 &&
        selectedIndex! < categories.length) {
      final sx = xForSlot(selectedIndex!);
      final selLabel = categories[selectedIndex!];
      final guideTop = padTop > 24.0 ? padTop - 8.0 : padTop;
      final guidePaint = Paint()
        ..color = isDark
            ? Colors.white.withValues(alpha: 0.24)
            : Colors.black.withValues(alpha: 0.14)
        ..strokeWidth = 1.0;
      canvas.drawLine(Offset(sx, guideTop), Offset(sx, padTop + usableH), guidePaint);

      for (var i = 0; i < data.length; i++) {
        final d = data[i];
        if (d.label != selLabel) continue;
        final sIdx = d.series != null ? seriesOrder.indexOf(d.series!.trim()) : 0;
        final ptColor = _resolveColor(d, sIdx >= 0 ? sIdx : i);
        final pt = Offset(sx, yForVal(d.value));
        final mark = _effectiveMark(d);
        if (mark == GbChartMarkType.bar) continue;
        canvas.drawCircle(pt, 7.5, Paint()..color = ptColor.withValues(alpha: 0.18));
        canvas.drawCircle(
          pt,
          4.8,
          Paint()..color = isDark ? const Color(0xFF1C1C1E) : Colors.white,
        );
        canvas.drawCircle(pt, 3.2, Paint()..color = ptColor);
      }
    }
  }

  Path _buildSmoothPath(List<Offset> pts) {
    final path = Path()..moveTo(pts.first.dx, pts.first.dy);
    for (var i = 1; i < pts.length; i++) {
      final prev = pts[i - 1];
      final cur = pts[i];
      final midX = (prev.dx + cur.dx) / 2;
      path.cubicTo(midX, prev.dy, midX, cur.dy, cur.dx, cur.dy);
    }
    return path;
  }

  @override
  bool shouldRepaint(covariant _SeriesChartPainter old) =>
      old.data != data ||
      old.categories != categories ||
      old.color != color ||
      old.isDark != isDark ||
      old.kind != kind ||
      old.selectedIndex != selectedIndex ||
      old.rules != rules ||
      old.yAxis != yAxis ||
      old.yScale != yScale ||
      old.padTop != padTop ||
      old.padLeft != padLeft;
}

class _PieChartPainter extends CustomPainter {
  const _PieChartPainter({
    required this.data,
    required this.palette,
    required this.donut,
    required this.holeColor,
    this.colorScale = const <String, Color>{},
    this.innerRadiusRatio = 0.56,
    this.angularInset = 1.5,
    this.selectedIndex,
  });

  final List<GbChartDatum> data;
  final List<Color> palette;
  final Map<String, Color> colorScale;
  final bool donut;
  final double innerRadiusRatio;
  final double angularInset;
  final Color holeColor;
  final int? selectedIndex;

  @override
  void paint(Canvas canvas, Size size) {
    final total = data.fold<double>(0.0, (sum, d) => sum + d.value.abs());
    if (total <= 0) return;
    final center = Offset(size.width / 2, size.height / 2);
    final baseRadius = math.min(size.width, size.height) / 2 - 5;
    final gapRad = data.length > 1 ? (angularInset / math.max(12.0, baseRadius)) : 0.0;
    var start = -math.pi / 2;
    for (var i = 0; i < data.length; i++) {
      final rawSweep = (data[i].value.abs() / total) * math.pi * 2;
      final sweep = math.max(0.02, rawSweep - gapRad);
      final isSel = selectedIndex == i;
      final r = isSel ? baseRadius + 4.0 : baseRadius;
      final rect = Rect.fromCircle(center: center, radius: r);
      final baseColor = colorScale[data[i].series ?? ''] ??
          colorScale[data[i].label] ??
          data[i].color ??
          palette[i % palette.length];
      final paint = Paint()
        ..color = (selectedIndex != null && !isSel)
            ? baseColor.withValues(alpha: 0.45)
            : baseColor
        ..style = PaintingStyle.fill;
      canvas.drawArc(rect, start + gapRad / 2, sweep, true, paint);
      start += rawSweep;
    }
    if (donut) {
      canvas.drawCircle(
        center,
        baseRadius * innerRadiusRatio,
        Paint()..color = holeColor,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _PieChartPainter old) =>
      old.data != data ||
      old.donut != donut ||
      old.innerRadiusRatio != innerRadiusRatio ||
      old.angularInset != angularInset ||
      old.holeColor != holeColor ||
      old.selectedIndex != selectedIndex;
}

// ---------------------------------------------------------------------------
// 9. Timeline & Avatar Components
// ---------------------------------------------------------------------------

class GbTimelineEntry {
  const GbTimelineEntry({
    required this.title,
    this.subtitle,
    this.timestamp,
    this.color,
    this.completed = false,
  });

  final String title;
  final String? subtitle;
  final String? timestamp;
  final Color? color;
  final bool completed;
}

class GbTimelineView extends StatelessWidget {
  const GbTimelineView({super.key, required this.entries});

  final List<GbTimelineEntry> entries;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    if (entries.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < entries.length; i++)
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  width: 22,
                  child: Column(
                    children: [
                      const SizedBox(height: 4),
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          color: entries[i].color ??
                              (entries[i].completed ? style.ok : style.primary),
                          shape: BoxShape.circle,
                        ),
                      ),
                      if (i + 1 < entries.length)
                        Expanded(
                          child: Container(
                            width: 1.5,
                            margin: const EdgeInsets.symmetric(vertical: 3),
                            color: style.borderStrong.withValues(alpha: 0.55),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Padding(
                    padding: EdgeInsets.only(bottom: i + 1 < entries.length ? 12 : 0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                entries[i].title,
                                style: style.textStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: style.text,
                                ),
                              ),
                            ),
                            if (entries[i].timestamp != null && entries[i].timestamp!.isNotEmpty)
                              Text(
                                entries[i].timestamp!,
                                style: style.textStyle(
                                  fontSize: 11,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                  color: style.textMuted,
                                ),
                              ),
                          ],
                        ),
                        if (entries[i].subtitle != null && entries[i].subtitle!.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            entries[i].subtitle!,
                            style: style.textStyle(
                              fontSize: 12.2,
                              height: style.bodyLineHeight,
                              color: style.textSecondary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }
}

class GbAvatarBadge extends StatelessWidget {
  const GbAvatarBadge({
    super.key,
    this.label = 'GB',
    this.imageUrl,
    this.size = 40.0,
    this.color,
    this.online = false,
  });

  final String label;
  final String? imageUrl;
  final double size;
  final Color? color;
  final bool online;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final bg = color ?? style.primary;
    final fg = style.isDark ? Color.lerp(bg, Colors.white, 0.24)! : bg;
    final cleanLabel = label.trim();
    final initials = cleanLabel.isEmpty
        ? 'GB'
        : (cleanLabel.runes.length <= 2
            ? cleanLabel.toUpperCase()
            : String.fromCharCodes(cleanLabel.runes.take(2)).toUpperCase());
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            key: const ValueKey('gb-avatar-badge-circle'),
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: bg.withValues(alpha: style.isDark ? 0.18 : 0.11),
              shape: BoxShape.circle,
              border: style.highContrast
                  ? Border.all(
                      color: style.borderStrong,
                      width: 1.0,
                    )
                  : null,
            ),
            clipBehavior: Clip.antiAlias,
            child: (imageUrl != null && isSafeScriptingNetworkUrl(imageUrl))
                ? Image.network(
                    imageUrl!.trim(),
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => Center(
                      child: Text(
                        initials,
                        style: style.textStyle(
                          fontSize: size * 0.36,
                          fontWeight: FontWeight.w700,
                          color: fg,
                        ),
                      ),
                    ),
                  )
                : Center(
                    child: Text(
                      initials,
                      style: style.textStyle(
                        fontSize: size * 0.36,
                        fontWeight: FontWeight.w700,
                        color: fg,
                      ),
                    ),
                  ),
          ),
          if (online)
            Positioned(
              right: 0,
              bottom: 0,
              child: Container(
                width: (size * 0.28).clamp(8.0, 14.0),
                height: (size * 0.28).clamp(8.0, 14.0),
                decoration: BoxDecoration(
                  color: style.ok,
                  shape: BoxShape.circle,
                  border: Border.all(color: style.surfaceSolid, width: 1.8),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 10. SwiftUI Vector Shape Primitive & Code Block & TTS Audio Bar
// ---------------------------------------------------------------------------

class GbVectorShape extends StatelessWidget {
  const GbVectorShape({
    super.key,
    required this.kind,
    this.width,
    this.height,
    this.cornerRadius = 12.0,
    this.fillColor,
    this.fillGradient,
    this.strokeColor,
    this.strokeWidth = 0.0,
    this.child,
  });

  /// `rectangle` | `rounded_rectangle` | `circle` | `capsule` | `ellipse`
  final String kind;
  final double? width;
  final double? height;
  final double cornerRadius;
  final Color? fillColor;
  final Gradient? fillGradient;
  final Color? strokeColor;
  final double strokeWidth;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final fill = fillGradient == null ? (fillColor ?? style.primary) : null;
    final norm = kind.trim().toLowerCase();
    final side = strokeWidth > 0
        ? BorderSide(color: strokeColor ?? style.border, width: strokeWidth)
        : BorderSide.none;
    final ShapeBorder shape = switch (norm) {
      'circle' => CircleBorder(side: side),
      'capsule' => StadiumBorder(side: side),
      'ellipse' => StadiumBorder(side: side),
      'rectangle' => RoundedRectangleBorder(borderRadius: BorderRadius.zero, side: side),
      _ => RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(cornerRadius),
          side: side,
        ),
    };
    final decoration = ShapeDecoration(
      color: fill,
      gradient: fillGradient,
      shape: shape,
    );
    if (width != null || height != null) {
      return Container(
        width: width,
        height: height ?? (width != null && norm == 'circle' ? width : null),
        decoration: decoration,
        alignment: child != null ? Alignment.center : null,
        child: child,
      );
    }
    return LayoutBuilder(
      builder: (_, box) {
        final boundedH = box.hasBoundedHeight && box.maxHeight > 0;
        final boundedW = box.hasBoundedWidth && box.maxWidth > 0;
        return Container(
          width: boundedW ? box.maxWidth : (child == null ? 36.0 : null),
          height: boundedH ? box.maxHeight : (child == null ? 36.0 : null),
          decoration: decoration,
          alignment: child != null ? Alignment.center : null,
          child: child,
        );
      },
    );
  }
}

class GbCodeBlockView extends StatefulWidget {
  const GbCodeBlockView({
    super.key,
    required this.code,
    this.language = '',
    this.onCopied,
  });

  final String code;
  final String language;
  final VoidCallback? onCopied;

  @override
  State<GbCodeBlockView> createState() => _GbCodeBlockViewState();
}

class _GbCodeBlockViewState extends State<GbCodeBlockView> {
  bool _copied = false;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final t = style.tokens;
    final codeBg = style.miniTheme != null
        ? style.surfaceSecondary
        : t.codeBg;
    final codeBar = style.miniTheme != null
        ? Color.alphaBlend(
            style.border.withValues(alpha: style.isDark ? 0.35 : 0.45),
            style.surfaceSolid,
          )
        : t.codeBar;
    return Container(
      decoration: ShapeDecoration(
        color: codeBg,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(style.scaleRadius(14)),
          side: BorderSide(color: style.border, width: style.borderWidth),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
            color: codeBar,
            child: Row(
              children: [
                Text(
                  widget.language.isNotEmpty ? widget.language : 'code',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    fontFamily: 'SF Mono',
                    fontFamilyFallback: const ['Menlo', 'monospace'],
                    color: style.textMuted,
                  ),
                ),
                const Spacer(),
                GestureDetector(
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: widget.code));
                    HapticFeedback.selectionClick();
                    setState(() => _copied = true);
                    widget.onCopied?.call();
                    Future<void>.delayed(const Duration(milliseconds: 1300), () {
                      if (mounted) setState(() => _copied = false);
                    });
                  },
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _copied ? CupertinoIcons.checkmark : CupertinoIcons.doc_on_doc,
                        size: 12,
                        color: _copied ? style.ok : style.textSecondary,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        _copied ? '已复制' : '复制',
                        style: style.textStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: _copied ? style.ok : style.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.all(12),
            child: SelectableText(
              widget.code,
              style: TextStyle(
                fontSize: 12.2,
                height: 1.5,
                fontFamily: 'SF Mono',
                fontFamilyFallback: const ['Menlo', 'monospace'],
                color: style.text,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class GbTtsAudioBar extends StatefulWidget {
  const GbTtsAudioBar({
    super.key,
    required this.text,
    this.title = '语音朗读',
  });

  final String text;
  final String title;

  @override
  State<GbTtsAudioBar> createState() => _GbTtsAudioBarState();
}

class _GbTtsAudioBarState extends State<GbTtsAudioBar> {
  bool _speaking = false;

  Future<void> _toggle() async {
    HapticFeedback.selectionClick();
    if (_speaking) {
      await GrassBagNativeBridge.instance.stopTts();
      if (mounted) setState(() => _speaking = false);
    } else {
      final ok = await GrassBagNativeBridge.instance.speakTts(widget.text);
      if (mounted) setState(() => _speaking = ok);
    }
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    return GrassBagNeutralGlassCard(
      borderRadius: style.scaleRadius(16),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          GrassBagFrostedIconBadge(
            icon: _speaking
                ? CupertinoIcons.stop_fill
                : CupertinoIcons.speaker_2_fill,
            accent: _speaking ? style.error : style.primary,
            size: 36,
            iconSize: 16,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  widget.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style.textStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: style.text,
                  ),
                ),
                Text(
                  widget.text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style.textStyle(
                    fontSize: 11.5,
                    color: style.textMuted,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          GrassBagIos27ActionButton(
            label: _speaking ? '停止' : '朗读',
            height: 32,
            variant: _speaking
                ? GrassBagIos27ButtonStyle.destructive
                : GrassBagIos27ButtonStyle.secondary,
            onTap: _toggle,
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 11. Zero-Dependency ISO/IEC 18004 QR Code Matrix Encoder & Native Painter
// ---------------------------------------------------------------------------

class GbQrEncoder {
  static const List<List<dynamic>?> _versionTableM = [
    null,
    [26, 10, 1, 16, 0, 0, <int>[]],
    [44, 16, 1, 28, 0, 0, <int>[6, 18]],
    [70, 26, 1, 44, 0, 0, <int>[6, 22]],
    [100, 18, 2, 32, 0, 0, <int>[6, 26]],
    [134, 24, 2, 43, 0, 0, <int>[6, 30]],
    [172, 16, 4, 27, 0, 0, <int>[6, 34]],
    [196, 18, 4, 31, 0, 0, <int>[6, 22, 38]],
    [242, 22, 2, 38, 2, 39, <int>[6, 24, 42]],
    [292, 22, 3, 36, 2, 37, <int>[6, 26, 46]],
    [346, 26, 4, 43, 1, 44, <int>[6, 28, 50]],
  ];

  static Uint8List? _gfExp;
  static Uint8List? _gfLog;
  static final Map<int, List<int>> _rsGenCache = <int, List<int>>{};

  static void _ensureGf() {
    if (_gfExp != null) return;
    final exp = Uint8List(512);
    final log = Uint8List(256);
    var x = 1;
    for (var i = 0; i < 255; i++) {
      exp[i] = x;
      log[x] = i;
      x <<= 1;
      if ((x & 0x100) != 0) x ^= 0x11d;
    }
    for (var i = 255; i < 512; i++) {
      exp[i] = exp[i - 255];
    }
    _gfExp = exp;
    _gfLog = log;
  }

  static int _gfMul(int a, int b) {
    if (a == 0 || b == 0) return 0;
    _ensureGf();
    return _gfExp![_gfLog![a] + _gfLog![b]];
  }

  static List<int> _rsGen(int degree) {
    final hit = _rsGenCache[degree];
    if (hit != null) return hit;
    _ensureGf();
    var poly = <int>[1];
    for (var i = 0; i < degree; i++) {
      final next = List<int>.filled(poly.length + 1, 0);
      final factor = _gfExp![i];
      for (var j = 0; j < poly.length; j++) {
        next[j] ^= poly[j];
        next[j + 1] ^= _gfMul(poly[j], factor);
      }
      poly = next;
    }
    _rsGenCache[degree] = poly;
    return poly;
  }

  static Uint8List _rsEc(List<int> data, int ecLen) {
    final gen = _rsGen(ecLen);
    final rem = Uint8List(ecLen);
    for (var i = 0; i < data.length; i++) {
      final factor = data[i] ^ rem[0];
      for (var j = 0; j < ecLen - 1; j++) {
        rem[j] = rem[j + 1] ^ _gfMul(gen[j + 1], factor);
      }
      rem[ecLen - 1] = _gfMul(gen[ecLen], factor);
    }
    return rem;
  }

  static List<Uint8List>? encodeMatrix(String text) {
    var bytes = utf8.encode(text);
    if (bytes.length > 213) {
      bytes = bytes.sublist(0, 213);
    }
    int version = -1;
    for (var v = 1; v < _versionTableM.length; v++) {
      final row = _versionTableM[v]!;
      final totalDataCw = (row[2] as int) * (row[3] as int) + (row[4] as int) * (row[5] as int);
      final countBits = v <= 9 ? 8 : 16;
      if (4 + countBits + bytes.length * 8 <= totalDataCw * 8) {
        version = v;
        break;
      }
    }
    if (version < 0) return null;

    final row = _versionTableM[version]!;
    final ecPerBlock = row[1] as int;
    final g1b = row[2] as int;
    final g1d = row[3] as int;
    final g2b = row[4] as int;
    final g2d = row[5] as int;
    final alignCoords = row[6] as List<int>;
    final totalDataCw = g1b * g1d + g2b * g2d;
    final countBits = version <= 9 ? 8 : 16;

    final bits = <int>[];
    void pushBits(int val, int len) {
      for (var i = len - 1; i >= 0; i--) {
        bits.add((val >>> i) & 1);
      }
    }

    pushBits(4, 4); // Byte mode
    pushBits(bytes.length, countBits);
    for (final b in bytes) {
      pushBits(b, 8);
    }
    final term = math.min(4, totalDataCw * 8 - bits.length);
    for (var i = 0; i < term; i++) {
      bits.add(0);
    }
    while (bits.length % 8 != 0) {
      bits.add(0);
    }
    final dataCw = <int>[];
    for (var i = 0; i < bits.length; i += 8) {
      var b = 0;
      for (var j = 0; j < 8; j++) {
        b = (b << 1) | bits[i + j];
      }
      dataCw.add(b);
    }
    const pad = [0xEC, 0x11];
    var pIdx = 0;
    while (dataCw.length < totalDataCw) {
      dataCw.add(pad[pIdx++ & 1]);
    }

    final dataBlocks = <List<int>>[];
    final ecBlocks = <Uint8List>[];
    var offset = 0;
    for (var i = 0; i < g1b; i++) {
      final blk = dataCw.sublist(offset, offset + g1d);
      offset += g1d;
      dataBlocks.add(blk);
      ecBlocks.add(_rsEc(blk, ecPerBlock));
    }
    for (var i = 0; i < g2b; i++) {
      final blk = dataCw.sublist(offset, offset + g2d);
      offset += g2d;
      dataBlocks.add(blk);
      ecBlocks.add(_rsEc(blk, ecPerBlock));
    }

    final codewords = <int>[];
    final maxDataLen = math.max(g1d, g2d);
    for (var i = 0; i < maxDataLen; i++) {
      for (final blk in dataBlocks) {
        if (i < blk.length) codewords.add(blk[i]);
      }
    }
    for (var i = 0; i < ecPerBlock; i++) {
      for (final ec in ecBlocks) {
        codewords.add(ec[i]);
      }
    }

    final size = version * 4 + 17;
    final modules = List<Uint8List>.generate(size, (_) => Uint8List(size));
    final isFunc = List<Uint8List>.generate(size, (_) => Uint8List(size));
    void setFunc(int r, int c, bool dark) {
      if (r < 0 || r >= size || c < 0 || c >= size) return;
      modules[r][c] = dark ? 1 : 0;
      isFunc[r][c] = 1;
    }

    void drawFinder(int top, int left) {
      for (var dr = -1; dr <= 7; dr++) {
        for (var dc = -1; dc <= 7; dc++) {
          final r = top + dr;
          final c = left + dc;
          if (r < 0 || r >= size || c < 0 || c >= size) continue;
          final inOuter = dr >= 0 && dr <= 6 && dc >= 0 && dc <= 6;
          final onBorder = dr == 0 || dr == 6 || dc == 0 || dc == 6;
          final inCore = dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4;
          setFunc(r, c, inOuter && (onBorder || inCore));
        }
      }
    }

    drawFinder(0, 0);
    drawFinder(0, size - 7);
    drawFinder(size - 7, 0);

    for (var i = 8; i < size - 8; i++) {
      setFunc(6, i, i % 2 == 0);
      setFunc(i, 6, i % 2 == 0);
    }

    for (final ar in alignCoords) {
      for (final ac in alignCoords) {
        if (isFunc[ar][ac] != 0) continue;
        for (var dr = -2; dr <= 2; dr++) {
          for (var dc = -2; dc <= 2; dc++) {
            final dist = math.max(dr.abs(), dc.abs());
            setFunc(ar + dr, ac + dc, dist != 1);
          }
        }
      }
    }

    for (var i = 0; i < 9; i++) {
      if (i != 6) {
        setFunc(8, i, false);
        setFunc(i, 8, false);
      }
    }
    for (var i = 0; i < 8; i++) {
      setFunc(8, size - 1 - i, false);
      setFunc(size - 1 - i, 8, false);
    }
    setFunc(size - 8, 8, true);

    if (version >= 7) {
      var rem = version << 12;
      for (var i = 17; i >= 12; i--) {
        if (((rem >>> i) & 1) != 0) rem ^= 0x1F25 << (i - 12);
      }
      final vBits = (version << 12) | rem;
      for (var i = 0; i < 18; i++) {
        final bit = ((vBits >>> i) & 1) != 0;
        final r = i ~/ 3;
        final c = size - 11 + (i % 3);
        setFunc(r, c, bit);
        setFunc(c, r, bit);
      }
    }

    // Place data bits
    var bitIdx = 0;
    final totalBits = codewords.length * 8;
    for (var right = size - 1; right >= 1; right -= 2) {
      if (right == 6) right = 5;
      final upward = ((right + 1) & 2) == 0;
      for (var vert = 0; vert < size; vert++) {
        final r = upward ? size - 1 - vert : vert;
        for (var j = 0; j < 2; j++) {
          final c = right - j;
          if (isFunc[r][c] != 0) continue;
          var bit = 0;
          if (bitIdx < totalBits) {
            bit = (codewords[bitIdx >>> 3] >>> (7 - (bitIdx & 7))) & 1;
            bitIdx++;
          }
          modules[r][c] = bit;
        }
      }
    }

    // Apply mask 0 (clean checkerboard, valid ISO/IEC 18004 format bits for ECC M = 00, mask = 0)
    const mask = 0;
    for (var r = 0; r < size; r++) {
      for (var c = 0; c < size; c++) {
        if (isFunc[r][c] == 0 && ((r + c) & 1) == 0) {
          modules[r][c] ^= 1;
        }
      }
    }

    const fmtData = (0 << 3) | mask;
    var fmtRem = fmtData << 10;
    for (var i = 14; i >= 10; i--) {
      if (((fmtRem >>> i) & 1) != 0) fmtRem ^= 0x537 << (i - 10);
    }
    final fmtBits = ((fmtData << 10) | fmtRem) ^ 0x5412;
    for (var i = 0; i <= 5; i++) {
      modules[i][8] = (fmtBits >>> i) & 1;
    }
    modules[7][8] = (fmtBits >>> 6) & 1;
    modules[8][8] = (fmtBits >>> 7) & 1;
    modules[8][7] = (fmtBits >>> 8) & 1;
    for (var i = 9; i < 15; i++) {
      modules[8][14 - i] = (fmtBits >>> i) & 1;
    }
    for (var i = 0; i < 8; i++) {
      modules[8][size - 1 - i] = (fmtBits >>> i) & 1;
    }
    for (var i = 8; i < 15; i++) {
      modules[size - 15 + i][8] = (fmtBits >>> i) & 1;
    }
    modules[size - 8][8] = 1;
    return modules;
  }
}

class GbQrCodeView extends StatelessWidget {
  const GbQrCodeView({
    super.key,
    required this.data,
    this.size = 168.0,
    this.foregroundColor = const Color(0xFF0F172A),
    this.backgroundColor = Colors.white,
    this.caption,
  });

  final String data;
  final double size;
  final Color foregroundColor;
  final Color backgroundColor;
  final String? caption;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final matrix = data.isEmpty ? null : GbQrEncoder.encodeMatrix(data);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: size,
          height: size,
          padding: const EdgeInsets.all(10),
          decoration: ShapeDecoration(
            color: backgroundColor,
            shape: RoundedSuperellipseBorder(
              borderRadius: BorderRadius.circular(style.scaleRadius(16)),
              side: BorderSide(color: style.border, width: style.borderWidth),
            ),
          ),
          child: matrix == null
              ? Center(
                  child: Icon(
                    CupertinoIcons.qrcode,
                    size: size * 0.4,
                    color: style.textMuted,
                  ),
                )
              : CustomPaint(
                  painter: _QrMatrixPainter(matrix: matrix, color: foregroundColor),
                ),
        ),
        if (caption != null && caption!.isNotEmpty) ...[
          const SizedBox(height: 6),
          Text(
            caption!,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: style.textStyle(fontSize: 11.5, color: style.textMuted),
          ),
        ],
      ],
    );
  }
}

class _QrMatrixPainter extends CustomPainter {
  const _QrMatrixPainter({required this.matrix, required this.color});

  final List<Uint8List> matrix;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final n = matrix.length;
    if (n == 0) return;
    final cell = math.min(size.width, size.height) / n;
    final dx = (size.width - cell * n) / 2;
    final dy = (size.height - cell * n) / 2;
    final paint = Paint()..color = color;
    for (var r = 0; r < n; r++) {
      final row = matrix[r];
      for (var c = 0; c < n; c++) {
        if (row[c] != 0) {
          canvas.drawRect(
            Rect.fromLTWH(dx + c * cell, dy + r * cell, cell + 0.25, cell + 0.25),
            paint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _QrMatrixPainter old) =>
      old.matrix != matrix || old.color != color;
}

// ---------------------------------------------------------------------------
// 12. 2D Immediate-Mode Canvas Surface (`<Canvas />` & `<TimelineCanvas />`)
// ---------------------------------------------------------------------------

class GbCanvasView extends StatelessWidget {
  const GbCanvasView({
    super.key,
    required this.commands,
    this.width,
    this.height = 180.0,
    this.backgroundColor,
    this.cornerRadius = 16.0,
  });

  final List<Map<String, dynamic>> commands;
  final double? width;
  final double height;
  final Color? backgroundColor;
  final double cornerRadius;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final resolvedR = style.scaleRadius(cornerRadius);
    final bg = backgroundColor ??
        (style.isDark ? const Color(0xFF1C1C1E) : Colors.white);
    final defaultFontFamily =
        style.fontFamily ?? DefaultTextStyle.of(context).style.fontFamily;
    return ClipRSuperellipse(
      borderRadius: BorderRadius.circular(resolvedR),
      child: Container(
        width: width ?? double.infinity,
        height: height,
        decoration: ShapeDecoration(
          color: bg,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(resolvedR),
            side: BorderSide(
              color: style.isDark
                  ? Colors.white.withValues(alpha: 0.08)
                  : Colors.black.withValues(alpha: 0.06),
              width: 0.5,
            ),
          ),
        ),
        child: CustomPaint(
          painter: _GbCanvasPainter(
            commands: commands,
            defaultColor: style.primary,
            defaultTextColor: style.isDark ? Colors.white : const Color(0xFF1C1C1E),
            defaultFontFamily: defaultFontFamily,
            clearColor: bg,
          ),
        ),
      ),
    );
  }
}

/// Frame-driven 2D Canvas (`<TimelineCanvas />`) powered by a real [Ticker].
///
/// Supports `fps` (default 60) or explicit `interval` throttling, `paused`
/// state toggling, and strict [Ticker.dispose] on unmount to prevent leaks.
class GbTimelineCanvasView extends StatefulWidget {
  const GbTimelineCanvasView({
    super.key,
    required this.commandsBuilder,
    this.fps = 60.0,
    this.interval,
    this.paused = false,
    this.width,
    this.height = 180.0,
    this.backgroundColor,
    this.cornerRadius = 16.0,
    this.onFrame,
  });

  final List<Map<String, dynamic>> Function(
    Size size,
    Duration elapsed,
    int frameCount,
  ) commandsBuilder;
  final double fps;
  final Duration? interval;
  final bool paused;
  final double? width;
  final double height;
  final Color? backgroundColor;
  final double cornerRadius;
  final void Function(Duration elapsed, int frameCount)? onFrame;

  @override
  State<GbTimelineCanvasView> createState() => _GbTimelineCanvasViewState();
}

class _GbTimelineCanvasViewState extends State<GbTimelineCanvasView>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  Duration _elapsed = Duration.zero;
  Duration _lastEmitted = Duration.zero;
  int _frameCount = 0;

  Duration get _minStep {
    if (widget.interval != null && widget.interval! > Duration.zero) {
      return widget.interval!;
    }
    final safeFps = widget.fps.isFinite ? widget.fps.clamp(1.0, 120.0) : 60.0;
    return Duration(microseconds: (1000000 / safeFps).round());
  }

  @override
  void initState() {
    super.initState();
    _ticker = createTicker(_onTick);
    if (!widget.paused) {
      _ticker.start();
    }
  }

  void _onTick(Duration elapsed) {
    if (!mounted || widget.paused) return;
    if (_frameCount == 0 || (elapsed - _lastEmitted) >= _minStep) {
      _lastEmitted = elapsed;
      _elapsed = elapsed;
      _frameCount += 1;
      widget.onFrame?.call(_elapsed, _frameCount);
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(covariant GbTimelineCanvasView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.paused != widget.paused) {
      if (widget.paused) {
        if (_ticker.isActive) _ticker.stop();
      } else {
        if (!_ticker.isActive) _ticker.start();
      }
    }
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (_, box) {
        final resolvedW = widget.width ??
            (box.maxWidth.isFinite && box.maxWidth > 0 ? box.maxWidth : 320.0);
        final size = Size(resolvedW, widget.height);
        final commands = widget.commandsBuilder(size, _elapsed, _frameCount);
        return GbCanvasView(
          key: const ValueKey('gb-timeline-canvas-surface'),
          commands: commands,
          width: widget.width,
          height: widget.height,
          backgroundColor: widget.backgroundColor,
          cornerRadius: widget.cornerRadius,
        );
      },
    );
  }
}

class _GbCanvasGradientSpec {
  _GbCanvasGradientSpec({
    required this.isRadial,
    required this.x0,
    required this.y0,
    required this.x1,
    required this.y1,
    this.r0 = 0.0,
    this.r1 = 1.0,
    List<({double offset, Color color})>? stops,
  }) : stops = stops ?? <({double offset, Color color})>[];

  final bool isRadial;
  final double x0;
  final double y0;
  final double x1;
  final double y1;
  final double r0;
  final double r1;
  final List<({double offset, Color color})> stops;

  ui.Shader? toShader(double alpha) {
    if (stops.isEmpty) return null;
    final sorted = List<({double offset, Color color})>.from(stops)
      ..sort((a, b) => a.offset.compareTo(b.offset));
    final colors = [
      for (final s in sorted) s.color.withValues(alpha: (s.color.a * alpha).clamp(0.0, 1.0)),
    ];
    final offsets = [
      for (final s in sorted) s.offset.clamp(0.0, 1.0),
    ];
    if (colors.length == 1) {
      colors.add(colors.first);
      offsets.add(1.0);
    }
    if (!isRadial) {
      return ui.Gradient.linear(
        Offset(x0, y0),
        Offset(x1, y1),
        colors,
        offsets,
      );
    }
    final radius = math.max(0.001, r1);
    return ui.Gradient.radial(
      Offset(x1, y1),
      radius,
      colors,
      offsets,
      TileMode.clamp,
      null,
      Offset(x0, y0),
      r0.clamp(0.0, radius),
    );
  }
}

class _GbCanvasDrawState {
  _GbCanvasDrawState({
    required this.fillColor,
    required this.strokeColor,
    this.fillGradientId,
    this.strokeGradientId,
    this.fillGradientInline,
    this.strokeGradientInline,
    this.lineWidth = 2.0,
    this.globalAlpha = 1.0,
    this.lineCap = StrokeCap.butt,
    this.lineJoin = StrokeJoin.miter,
    List<double>? lineDash,
    this.lineDashOffset = 0.0,
    this.shadowBlur = 0.0,
    this.shadowColor = const Color(0x00000000),
    this.shadowOffsetX = 0.0,
    this.shadowOffsetY = 0.0,
    this.fontSize = 13.0,
    this.fontWeight = FontWeight.w500,
    this.fontFamily,
    this.textAlign = TextAlign.left,
    this.textBaseline = 'alphabetic',
  }) : lineDash = lineDash ?? <double>[];

  Color fillColor;
  Color strokeColor;
  String? fillGradientId;
  String? strokeGradientId;
  _GbCanvasGradientSpec? fillGradientInline;
  _GbCanvasGradientSpec? strokeGradientInline;
  double lineWidth;
  double globalAlpha;
  StrokeCap lineCap;
  StrokeJoin lineJoin;
  List<double> lineDash;
  double lineDashOffset;
  double shadowBlur;
  Color shadowColor;
  double shadowOffsetX;
  double shadowOffsetY;
  double fontSize;
  FontWeight fontWeight;
  String? fontFamily;
  TextAlign textAlign;
  String textBaseline;

  _GbCanvasDrawState clone() => _GbCanvasDrawState(
        fillColor: fillColor,
        strokeColor: strokeColor,
        fillGradientId: fillGradientId,
        strokeGradientId: strokeGradientId,
        fillGradientInline: fillGradientInline,
        strokeGradientInline: strokeGradientInline,
        lineWidth: lineWidth,
        globalAlpha: globalAlpha,
        lineCap: lineCap,
        lineJoin: lineJoin,
        lineDash: List<double>.from(lineDash),
        lineDashOffset: lineDashOffset,
        shadowBlur: shadowBlur,
        shadowColor: shadowColor,
        shadowOffsetX: shadowOffsetX,
        shadowOffsetY: shadowOffsetY,
        fontSize: fontSize,
        fontWeight: fontWeight,
        fontFamily: fontFamily,
        textAlign: textAlign,
        textBaseline: textBaseline,
      );
}

class _GbCanvasPainter extends CustomPainter {
  const _GbCanvasPainter({
    required this.commands,
    required this.defaultColor,
    required this.defaultTextColor,
    this.defaultFontFamily,
    this.clearColor = Colors.transparent,
  });

  final List<Map<String, dynamic>> commands;
  final Color defaultColor;
  final Color defaultTextColor;
  final String? defaultFontFamily;
  final Color clearColor;

  static double _d(Object? v, [double fallback = 0.0]) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v.trim()) ?? fallback;
    return fallback;
  }

  static Color _c(Object? v, Color fallback) {
    if (v is Color) return v;
    if (v is String && v.trim().isNotEmpty) {
      final s = v.trim().toLowerCase();
      if (s.startsWith('rgba(') || s.startsWith('rgb(')) {
        final inner = s.substring(s.indexOf('(') + 1, s.lastIndexOf(')'));
        final parts = inner.split(',').map((e) => double.tryParse(e.trim())).toList();
        if (parts.length >= 3 && parts[0] != null && parts[1] != null && parts[2] != null) {
          final a = parts.length >= 4 && parts[3] != null ? parts[3]!.clamp(0.0, 1.0) : 1.0;
          return Color.fromRGBO(
            parts[0]!.round().clamp(0, 255),
            parts[1]!.round().clamp(0, 255),
            parts[2]!.round().clamp(0, 255),
            a,
          );
        }
      }
      return switch (s) {
        'red' => const Color(0xFFFF3B30),
        'orange' => const Color(0xFFFF9500),
        'yellow' => const Color(0xFFFFCC00),
        'green' => const Color(0xFF34C759),
        'teal' => const Color(0xFF14B8A6),
        'blue' => const Color(0xFF007AFF),
        'indigo' => const Color(0xFF5856D6),
        'purple' => const Color(0xFFAF52DE),
        'pink' => const Color(0xFFFF2D55),
        'white' => Colors.white,
        'black' => Colors.black,
        'gray' || 'grey' => const Color(0xFF8E8E93),
        'clear' || 'transparent' => Colors.transparent,
        _ => GbColorPickerControl.parseHex(s, fallback: fallback),
      };
    }
    return fallback;
  }

  static StrokeCap _parseLineCap(Object? v, StrokeCap fallback) {
    final s = (v ?? '').toString().trim().toLowerCase();
    return switch (s) {
      'butt' => StrokeCap.butt,
      'round' => StrokeCap.round,
      'square' => StrokeCap.square,
      _ => fallback,
    };
  }

  static StrokeJoin _parseLineJoin(Object? v, StrokeJoin fallback) {
    final s = (v ?? '').toString().trim().toLowerCase();
    return switch (s) {
      'miter' => StrokeJoin.miter,
      'round' => StrokeJoin.round,
      'bevel' => StrokeJoin.bevel,
      _ => fallback,
    };
  }

  static _GbCanvasGradientSpec? _parseGradientMap(Map<Object?, Object?> raw) {
    final type = (raw['type'] ?? raw['kind'] ?? '').toString().trim().toLowerCase();
    if (type != 'linear' && type != 'radial' && !raw.containsKey('stops')) {
      return null;
    }
    final isRadial = type == 'radial' || raw.containsKey('r1') || raw.containsKey('r0');
    final spec = _GbCanvasGradientSpec(
      isRadial: isRadial,
      x0: _d(raw['x0']),
      y0: _d(raw['y0']),
      x1: _d(raw['x1'], isRadial ? _d(raw['x0']) : 100.0),
      y1: _d(raw['y1'], isRadial ? _d(raw['y0']) : 0.0),
      r0: _d(raw['r0']),
      r1: _d(raw['r1'] ?? raw['r'], 60.0),
    );
    final rawStops = raw['stops'];
    if (rawStops is List) {
      for (var i = 0; i < rawStops.length; i++) {
        final item = rawStops[i];
        if (item is Map) {
          final offset = _d(
            item['offset'] ?? item['stop'],
            rawStops.length <= 1 ? 0.0 : i / (rawStops.length - 1),
          );
          final color = _c(item['color'], Colors.transparent);
          spec.stops.add((offset: offset, color: color));
        } else if (item is String) {
          final offset = rawStops.length <= 1 ? 0.0 : i / (rawStops.length - 1);
          spec.stops.add((offset: offset, color: _c(item, Colors.transparent)));
        }
      }
    }
    return spec;
  }

  static Path _dashPath(Path source, List<double> pattern, double offset) {
    final clean = [
      for (final seg in pattern)
        if (seg.isFinite && seg > 0) seg,
    ];
    if (clean.isEmpty) return source;
    final eff = clean.length.isOdd ? [...clean, ...clean] : clean;
    final cycle = eff.fold<double>(0.0, (a, b) => a + b);
    if (cycle <= 0) return source;

    final out = Path();
    for (final metric in source.computeMetrics()) {
      var dist = -(offset % cycle);
      if (dist > 0) dist -= cycle;
      var idx = 0;
      while (dist < metric.length) {
        final segLen = eff[idx % eff.length];
        final start = math.max(0.0, dist);
        final end = math.min(metric.length, dist + segLen);
        if (idx.isEven && end > start) {
          out.addPath(metric.extractPath(start, end), Offset.zero);
        }
        dist += segLen;
        idx += 1;
      }
    }
    return out;
  }

  static void _parseFontString(String font, _GbCanvasDrawState st) {
    final trimmed = font.trim();
    if (trimmed.isEmpty) return;
    if (trimmed.toLowerCase().contains('bold') || trimmed.contains('700')) {
      st.fontWeight = FontWeight.w700;
    } else if (trimmed.contains('600') || trimmed.toLowerCase().contains('semibold')) {
      st.fontWeight = FontWeight.w600;
    } else if (trimmed.contains('300') || trimmed.toLowerCase().contains('light')) {
      st.fontWeight = FontWeight.w300;
    } else {
      st.fontWeight = FontWeight.w400;
    }
    final sizeMatch = RegExp(r'(\d+(?:\.\d+)?)px').firstMatch(trimmed);
    if (sizeMatch != null) {
      final parsed = double.tryParse(sizeMatch.group(1)!);
      if (parsed != null && parsed > 0) {
        st.fontSize = parsed.clamp(4.0, 200.0);
      }
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    var st = _GbCanvasDrawState(
      fillColor: defaultColor,
      strokeColor: defaultColor,
      fontFamily: defaultFontFamily,
    );
    final stateStack = <_GbCanvasDrawState>[];
    final gradients = <String, _GbCanvasGradientSpec>{};
    Path? activePath;
    var canvasSaveDepth = 0;

    Paint makeFill(Object? overrideStyle) {
      final paint = Paint()
        ..style = PaintingStyle.fill
        ..isAntiAlias = true;
      _GbCanvasGradientSpec? grad;
      if (overrideStyle is Map) {
        grad = _parseGradientMap(overrideStyle);
      } else if (overrideStyle is String && gradients.containsKey(overrideStyle)) {
        grad = gradients[overrideStyle];
      } else if (overrideStyle == null) {
        grad = st.fillGradientInline ??
            (st.fillGradientId != null ? gradients[st.fillGradientId!] : null);
      }
      final shader = grad?.toShader(st.globalAlpha);
      if (shader != null) {
        paint.shader = shader;
      } else {
        final col = _c(overrideStyle, st.fillColor);
        paint.color = col.withValues(alpha: (col.a * st.globalAlpha).clamp(0.0, 1.0));
      }
      return paint;
    }

    Paint makeStroke(Object? overrideStyle, Object? overrideWidth) {
      final paint = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = _d(overrideWidth, st.lineWidth).clamp(0.25, 96.0)
        ..strokeCap = st.lineCap
        ..strokeJoin = st.lineJoin
        ..isAntiAlias = true;
      _GbCanvasGradientSpec? grad;
      if (overrideStyle is Map) {
        grad = _parseGradientMap(overrideStyle);
      } else if (overrideStyle is String && gradients.containsKey(overrideStyle)) {
        grad = gradients[overrideStyle];
      } else if (overrideStyle == null) {
        grad = st.strokeGradientInline ??
            (st.strokeGradientId != null ? gradients[st.strokeGradientId!] : null);
      }
      final shader = grad?.toShader(st.globalAlpha);
      if (shader != null) {
        paint.shader = shader;
      } else {
        final col = _c(overrideStyle, st.strokeColor);
        paint.color = col.withValues(alpha: (col.a * st.globalAlpha).clamp(0.0, 1.0));
      }
      return paint;
    }

    bool hasShadow() =>
        st.shadowColor.a > 0 &&
        (st.shadowBlur > 0 || st.shadowOffsetX != 0 || st.shadowOffsetY != 0);

    void drawWithOptionalShadow(void Function(Paint paint) drawer, Paint paint) {
      if (hasShadow()) {
        final shadowPaint = Paint()
          ..style = paint.style
          ..strokeWidth = paint.strokeWidth
          ..strokeCap = paint.strokeCap
          ..strokeJoin = paint.strokeJoin
          ..isAntiAlias = true
          ..color = st.shadowColor.withValues(
            alpha: (st.shadowColor.a * st.globalAlpha).clamp(0.0, 1.0),
          );
        if (st.shadowBlur > 0) {
          shadowPaint.maskFilter = MaskFilter.blur(
            BlurStyle.normal,
            st.shadowBlur * 0.5,
          );
        }
        canvas.save();
        canvas.translate(st.shadowOffsetX, st.shadowOffsetY);
        drawer(shadowPaint);
        canvas.restore();
      }
      drawer(paint);
    }

    void drawStrokedPath(Path path, Paint paint) {
      final target = st.lineDash.isNotEmpty
          ? _dashPath(path, st.lineDash, st.lineDashOffset)
          : path;
      drawWithOptionalShadow((p) => canvas.drawPath(target, p), paint);
    }

    void drawTextCommand(Map<String, dynamic> cmd, {required bool isStroke}) {
      final text = (cmd['text'] ?? '').toString();
      if (text.isEmpty) return;
      final fontSize = _d(cmd['fontSize'] ?? cmd['size'], st.fontSize);
      final weight = cmd['bold'] == true ? FontWeight.w700 : st.fontWeight;
      final baseColor = isStroke
          ? _c(cmd['color'], st.strokeColor)
          : _c(cmd['color'], cmd.containsKey('color') ? st.fillColor : defaultTextColor);
      final textPaint = isStroke
          ? makeStroke(cmd['color'], cmd['lineWidth'] ?? 1.0)
          : null;
      final tp = TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(
            fontSize: fontSize,
            fontWeight: weight,
            fontFamily: cmd['fontFamily']?.toString() ?? st.fontFamily,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: textPaint == null
                ? baseColor.withValues(alpha: (baseColor.a * st.globalAlpha).clamp(0.0, 1.0))
                : null,
            foreground: textPaint,
          ),
        ),
        textAlign: st.textAlign,
        textDirection: TextDirection.ltr,
      )..layout(maxWidth: _d(cmd['maxWidth'], size.width));

      var dx = _d(cmd['x']);
      var dy = _d(cmd['y']);
      if (st.textAlign == TextAlign.center) {
        dx -= tp.width / 2;
      } else if (st.textAlign == TextAlign.right || st.textAlign == TextAlign.end) {
        dx -= tp.width;
      }
      switch (st.textBaseline) {
        case 'middle':
          dy -= tp.height / 2;
        case 'bottom' || 'ideographic':
          dy -= tp.height;
        case 'alphabetic':
          dy -= tp.computeDistanceToActualBaseline(TextBaseline.alphabetic);
        case 'top' || 'hanging':
        default:
          break;
      }
      if (hasShadow()) {
        final shadowTp = TextPainter(
          text: TextSpan(
            text: text,
            style: TextStyle(
              fontSize: fontSize,
              fontWeight: weight,
              fontFamily: cmd['fontFamily']?.toString() ?? st.fontFamily,
              foreground: Paint()
                ..color = st.shadowColor.withValues(
                  alpha: (st.shadowColor.a * st.globalAlpha).clamp(0.0, 1.0),
                )
                ..maskFilter = st.shadowBlur > 0
                    ? MaskFilter.blur(BlurStyle.normal, st.shadowBlur * 0.5)
                    : null,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout(maxWidth: _d(cmd['maxWidth'], size.width));
        shadowTp.paint(canvas, Offset(dx + st.shadowOffsetX, dy + st.shadowOffsetY));
      }
      tp.paint(canvas, Offset(dx, dy));
    }

    for (final cmd in commands) {
      final op = (cmd['op'] ?? cmd['type'] ?? '').toString().trim().toLowerCase();
      switch (op) {
        case 'save':
          stateStack.add(st.clone());
          canvas.save();
          canvasSaveDepth += 1;
        case 'restore':
          if (stateStack.isNotEmpty) {
            st = stateStack.removeLast();
          }
          if (canvasSaveDepth > 0) {
            canvas.restore();
            canvasSaveDepth -= 1;
          }
        case 'translate':
          canvas.translate(_d(cmd['x'] ?? cmd['dx']), _d(cmd['y'] ?? cmd['dy']));
        case 'rotate':
          canvas.rotate(_d(cmd['angle'] ?? cmd['radians']));
        case 'scale':
          final sx = _d(cmd['x'] ?? cmd['sx'], 1.0);
          final sy = _d(cmd['y'] ?? cmd['sy'], sx);
          canvas.scale(sx, sy);
        case 'settransform':
          final a = _d(cmd['a'], 1.0);
          final b = _d(cmd['b'], 0.0);
          final c = _d(cmd['c'], 0.0);
          final d = _d(cmd['d'], 1.0);
          final e = _d(cmd['e'], 0.0);
          final f = _d(cmd['f'], 0.0);
          canvas.transform(
            Matrix4(
              a, b, 0, 0,
              c, d, 0, 0,
              0, 0, 1, 0,
              e, f, 0, 1,
            ).storage,
          );
        case 'resettransform':
          while (canvasSaveDepth > 0) {
            canvas.restore();
            canvasSaveDepth -= 1;
          }
        case 'createlineargradient':
          final id = (cmd['id'] ?? 'grad_${gradients.length}').toString();
          final spec = _GbCanvasGradientSpec(
            isRadial: false,
            x0: _d(cmd['x0']),
            y0: _d(cmd['y0']),
            x1: _d(cmd['x1'], size.width),
            y1: _d(cmd['y1']),
          );
          final parsed = _parseGradientMap(cmd);
          if (parsed != null && parsed.stops.isNotEmpty) {
            spec.stops.addAll(parsed.stops);
          }
          gradients[id] = spec;
        case 'createradialgradient':
          final id = (cmd['id'] ?? 'grad_${gradients.length}').toString();
          final spec = _GbCanvasGradientSpec(
            isRadial: true,
            x0: _d(cmd['x0']),
            y0: _d(cmd['y0']),
            r0: _d(cmd['r0']),
            x1: _d(cmd['x1'], _d(cmd['x0'])),
            y1: _d(cmd['y1'], _d(cmd['y0'])),
            r1: _d(cmd['r1'] ?? cmd['r'], 60.0),
          );
          final parsed = _parseGradientMap(cmd);
          if (parsed != null && parsed.stops.isNotEmpty) {
            spec.stops.addAll(parsed.stops);
          }
          gradients[id] = spec;
        case 'addcolorstop':
          final id = (cmd['id'] ?? cmd['gradientId'] ?? '').toString();
          final target = gradients[id];
          if (target != null) {
            target.stops.add((
              offset: _d(cmd['offset'] ?? cmd['stop']).clamp(0.0, 1.0),
              color: _c(cmd['color'], Colors.transparent),
            ));
          }
        case 'setfill' || 'fillstyle':
          final val = cmd['value'] ?? cmd['style'] ?? cmd['color'];
          if (val is Map) {
            st.fillGradientInline = _parseGradientMap(val);
            st.fillGradientId = null;
          } else if (val is String && gradients.containsKey(val)) {
            st.fillGradientId = val;
            st.fillGradientInline = null;
          } else {
            st.fillGradientId = null;
            st.fillGradientInline = null;
            st.fillColor = _c(val, st.fillColor);
          }
        case 'setstroke' || 'strokestyle':
          final val = cmd['value'] ?? cmd['style'] ?? cmd['color'];
          if (val is Map) {
            st.strokeGradientInline = _parseGradientMap(val);
            st.strokeGradientId = null;
          } else if (val is String && gradients.containsKey(val)) {
            st.strokeGradientId = val;
            st.strokeGradientInline = null;
          } else {
            st.strokeGradientId = null;
            st.strokeGradientInline = null;
            st.strokeColor = _c(val, st.strokeColor);
          }
        case 'setlinewidth' || 'linewidth':
          st.lineWidth = _d(cmd['width'] ?? cmd['value'], st.lineWidth).clamp(0.25, 96.0);
        case 'setalpha' || 'alpha' || 'globalalpha':
          st.globalAlpha = _d(cmd['alpha'] ?? cmd['value'], 1.0).clamp(0.0, 1.0);
        case 'setlinecap' || 'linecap':
          st.lineCap = _parseLineCap(cmd['cap'] ?? cmd['value'], st.lineCap);
        case 'setlinejoin' || 'linejoin':
          st.lineJoin = _parseLineJoin(cmd['join'] ?? cmd['value'], st.lineJoin);
        case 'setlinedash' || 'linedash':
          final raw = cmd['segments'] ?? cmd['dash'] ?? cmd['value'];
          if (raw is List) {
            st.lineDash = [
              for (final item in raw)
                if (_d(item) > 0) _d(item),
            ];
          } else {
            st.lineDash = <double>[];
          }
        case 'linedashoffset' || 'setlinedashoffset':
          st.lineDashOffset = _d(cmd['offset'] ?? cmd['value']);
        case 'shadowblur' || 'setshadowblur':
          st.shadowBlur = _d(cmd['blur'] ?? cmd['value']).clamp(0.0, 64.0);
        case 'shadowcolor' || 'setshadowcolor':
          st.shadowColor = _c(cmd['color'] ?? cmd['value'], Colors.transparent);
        case 'shadowoffsetx' || 'setshadowoffsetx':
          st.shadowOffsetX = _d(cmd['x'] ?? cmd['value']);
        case 'shadowoffsety' || 'setshadowoffsety':
          st.shadowOffsetY = _d(cmd['y'] ?? cmd['value']);
        case 'font' || 'setfont':
          final rawFont = cmd['font'] ?? cmd['value'];
          if (rawFont is String) _parseFontString(rawFont, st);
          if (cmd['fontSize'] != null || cmd['size'] != null) {
            st.fontSize = _d(cmd['fontSize'] ?? cmd['size'], st.fontSize);
          }
          if (cmd['fontFamily'] != null) {
            st.fontFamily = cmd['fontFamily'].toString();
          }
        case 'textalign' || 'settextalign':
          final a = (cmd['align'] ?? cmd['value'] ?? '').toString().toLowerCase();
          st.textAlign = switch (a) {
            'center' => TextAlign.center,
            'right' || 'end' => TextAlign.right,
            _ => TextAlign.left,
          };
        case 'textbaseline' || 'settextbaseline':
          st.textBaseline = (cmd['baseline'] ?? cmd['value'] ?? 'alphabetic')
              .toString()
              .toLowerCase();
        case 'clear':
          canvas.drawRect(
            Offset.zero & size,
            Paint()..color = _c(cmd['color'], clearColor),
          );
        case 'clearrect':
          canvas.drawRect(
            Rect.fromLTWH(
              _d(cmd['x']),
              _d(cmd['y']),
              _d(cmd['w'] ?? cmd['width']),
              _d(cmd['h'] ?? cmd['height']),
            ),
            Paint()..color = _c(cmd['color'], clearColor),
          );
        case 'fillrect':
          final rect = Rect.fromLTWH(
            _d(cmd['x']),
            _d(cmd['y']),
            _d(cmd['w'] ?? cmd['width']),
            _d(cmd['h'] ?? cmd['height']),
          );
          drawWithOptionalShadow(
            (p) => canvas.drawRect(rect, p),
            makeFill(cmd['color'] ?? cmd['style']),
          );
        case 'strokerect':
          final rect = Rect.fromLTWH(
            _d(cmd['x']),
            _d(cmd['y']),
            _d(cmd['w'] ?? cmd['width']),
            _d(cmd['h'] ?? cmd['height']),
          );
          if (st.lineDash.isNotEmpty) {
            drawStrokedPath(
              Path()..addRect(rect),
              makeStroke(cmd['color'] ?? cmd['style'], cmd['lineWidth']),
            );
          } else {
            drawWithOptionalShadow(
              (p) => canvas.drawRect(rect, p),
              makeStroke(cmd['color'] ?? cmd['style'], cmd['lineWidth']),
            );
          }
        case 'rect':
          final rect = Rect.fromLTWH(
            _d(cmd['x']),
            _d(cmd['y']),
            _d(cmd['w'] ?? cmd['width']),
            _d(cmd['h'] ?? cmd['height']),
          );
          if (activePath != null) {
            activePath.addRect(rect);
          } else {
            drawWithOptionalShadow(
              (p) => canvas.drawRect(rect, p),
              makeFill(cmd['color'] ?? cmd['style']),
            );
          }
        case 'roundrect':
          final r = Radius.circular(_d(cmd['radius'] ?? cmd['radii'] ?? cmd['cornerRadius'], 8));
          final rrect = RRect.fromRectAndRadius(
            Rect.fromLTWH(
              _d(cmd['x']),
              _d(cmd['y']),
              _d(cmd['w'] ?? cmd['width']),
              _d(cmd['h'] ?? cmd['height']),
            ),
            r,
          );
          activePath ??= Path();
          activePath.addRRect(rrect);
        case 'fillroundedrect' || 'rrect':
          final r = Radius.circular(_d(cmd['radius'] ?? cmd['cornerRadius'], 8));
          final rrect = RRect.fromRectAndRadius(
            Rect.fromLTWH(
              _d(cmd['x']),
              _d(cmd['y']),
              _d(cmd['w'] ?? cmd['width']),
              _d(cmd['h'] ?? cmd['height']),
            ),
            r,
          );
          drawWithOptionalShadow(
            (p) => canvas.drawRRect(rrect, p),
            makeFill(cmd['color'] ?? cmd['style']),
          );
        case 'strokeroundedrect':
          final r = Radius.circular(_d(cmd['radius'] ?? cmd['cornerRadius'], 8));
          final rrect = RRect.fromRectAndRadius(
            Rect.fromLTWH(
              _d(cmd['x']),
              _d(cmd['y']),
              _d(cmd['w'] ?? cmd['width']),
              _d(cmd['h'] ?? cmd['height']),
            ),
            r,
          );
          if (st.lineDash.isNotEmpty) {
            drawStrokedPath(
              Path()..addRRect(rrect),
              makeStroke(cmd['color'] ?? cmd['style'], cmd['lineWidth']),
            );
          } else {
            drawWithOptionalShadow(
              (p) => canvas.drawRRect(rrect, p),
              makeStroke(cmd['color'] ?? cmd['style'], cmd['lineWidth']),
            );
          }
        case 'fillcircle' || 'circle':
          final center = Offset(_d(cmd['cx'] ?? cmd['x']), _d(cmd['cy'] ?? cmd['y']));
          final radius = _d(cmd['r'] ?? cmd['radius'], 12);
          drawWithOptionalShadow(
            (p) => canvas.drawCircle(center, radius, p),
            makeFill(cmd['color'] ?? cmd['style']),
          );
        case 'strokecircle':
          final center = Offset(_d(cmd['cx'] ?? cmd['x']), _d(cmd['cy'] ?? cmd['y']));
          final radius = _d(cmd['r'] ?? cmd['radius'], 12);
          if (st.lineDash.isNotEmpty) {
            drawStrokedPath(
              Path()..addOval(Rect.fromCircle(center: center, radius: radius)),
              makeStroke(cmd['color'] ?? cmd['style'], cmd['lineWidth']),
            );
          } else {
            drawWithOptionalShadow(
              (p) => canvas.drawCircle(center, radius, p),
              makeStroke(cmd['color'] ?? cmd['style'], cmd['lineWidth']),
            );
          }
        case 'line' || 'drawline':
          final p1 = Offset(_d(cmd['x1']), _d(cmd['y1']));
          final p2 = Offset(_d(cmd['x2']), _d(cmd['y2']));
          final stroke = makeStroke(cmd['color'] ?? cmd['style'], cmd['lineWidth']);
          if (st.lineDash.isNotEmpty) {
            drawStrokedPath(
              Path()
                ..moveTo(p1.dx, p1.dy)
                ..lineTo(p2.dx, p2.dy),
              stroke,
            );
          } else {
            drawWithOptionalShadow((p) => canvas.drawLine(p1, p2, p), stroke);
          }
        case 'beginpath':
          activePath = Path();
        case 'moveto':
          activePath ??= Path();
          activePath.moveTo(_d(cmd['x']), _d(cmd['y']));
        case 'lineto':
          activePath ??= Path();
          activePath.lineTo(_d(cmd['x']), _d(cmd['y']));
        case 'quadto' || 'quadraticcurveto':
          activePath ??= Path();
          activePath.quadraticBezierTo(
            _d(cmd['cpx'] ?? cmd['cx']),
            _d(cmd['cpy'] ?? cmd['cy']),
            _d(cmd['x']),
            _d(cmd['y']),
          );
        case 'beziercurveto' || 'cubicto':
          activePath ??= Path();
          activePath.cubicTo(
            _d(cmd['cp1x']),
            _d(cmd['cp1y']),
            _d(cmd['cp2x']),
            _d(cmd['cp2y']),
            _d(cmd['x']),
            _d(cmd['y']),
          );
        case 'arc' || 'drawarc':
          final r = _d(cmd['r'] ?? cmd['radius'], 24).abs();
          final rect = Rect.fromCircle(
            center: Offset(_d(cmd['cx'] ?? cmd['x']), _d(cmd['cy'] ?? cmd['y'])),
            radius: r,
          );
          final start = _d(cmd['startAngle']);
          double sweep;
          if (cmd.containsKey('endAngle')) {
            final end = _d(cmd['endAngle'], math.pi * 2);
            final ccw = cmd['counterclockwise'] == true || cmd['anticlockwise'] == true;
            sweep = end - start;
            if (ccw && sweep >= 0) sweep -= math.pi * 2;
            if (!ccw && sweep <= 0 && (end - start).abs() > 1e-6) sweep += math.pi * 2;
          } else {
            sweep = _d(cmd['sweepAngle'], math.pi);
          }
          if (activePath != null && op == 'arc' && cmd['immediate'] != true) {
            if (sweep.abs() >= math.pi * 2 - 1e-4) {
              activePath.addOval(rect);
            } else {
              activePath.arcTo(rect, start, sweep, false);
            }
          } else {
            final useFill = cmd['fill'] == true;
            final paint = useFill
                ? makeFill(cmd['color'] ?? cmd['style'])
                : makeStroke(cmd['color'] ?? cmd['style'], cmd['lineWidth']);
            drawWithOptionalShadow(
              (p) => canvas.drawArc(rect, start, sweep, useFill, p),
              paint,
            );
          }
        case 'ellipse':
          final cx = _d(cmd['cx'] ?? cmd['x']);
          final cy = _d(cmd['cy'] ?? cmd['y']);
          final rx = _d(cmd['radiusX'] ?? cmd['rx'], 20).abs();
          final ry = _d(cmd['radiusY'] ?? cmd['ry'], rx).abs();
          final rect = Rect.fromCenter(center: Offset(cx, cy), width: rx * 2, height: ry * 2);
          activePath ??= Path();
          activePath.addOval(rect);
        case 'closepath':
          activePath?.close();
        case 'clip':
          if (activePath != null) {
            if (cmd['fillRule']?.toString().toLowerCase() == 'evenodd') {
              activePath.fillType = PathFillType.evenOdd;
            }
            canvas.clipPath(activePath);
          }
        case 'fill' || 'fillpath':
          if (activePath != null) {
            if (cmd['fillRule']?.toString().toLowerCase() == 'evenodd') {
              activePath.fillType = PathFillType.evenOdd;
            }
            final pathToDraw = activePath;
            drawWithOptionalShadow(
              (p) => canvas.drawPath(pathToDraw, p),
              makeFill(cmd['color'] ?? cmd['style']),
            );
          }
        case 'stroke' || 'strokepath':
          if (activePath != null) {
            drawStrokedPath(
              activePath,
              makeStroke(cmd['color'] ?? cmd['style'], cmd['lineWidth']),
            );
          }
        case 'filltext' || 'text' || 'drawtext':
          drawTextCommand(cmd, isStroke: false);
        case 'stroketext':
          drawTextCommand(cmd, isStroke: true);
      }
    }

    while (canvasSaveDepth > 0) {
      canvas.restore();
      canvasSaveDepth -= 1;
    }
  }

  @override
  bool shouldRepaint(covariant _GbCanvasPainter old) =>
      old.commands != commands ||
      old.defaultColor != defaultColor ||
      old.clearColor != clearColor;
}

// ---------------------------------------------------------------------------
// 13. Sortable Native Data Table (`<Table />`)
// ---------------------------------------------------------------------------

class GbTableColumn {
  const GbTableColumn({
    required this.key,
    required this.title,
    this.align = TextAlign.left,
    this.width,
  });

  final String key;
  final String title;
  final TextAlign align;
  final double? width;
}

class GbDataTableView extends StatefulWidget {
  const GbDataTableView({
    super.key,
    required this.columns,
    required this.rows,
    this.sortable = true,
    this.striped = true,
    this.emptyText = '暂无数据',
    this.onRowTap,
  });

  final List<GbTableColumn> columns;
  final List<Map<String, Object?>> rows;
  final bool sortable;
  final bool striped;
  final String emptyText;
  final void Function(Map<String, Object?> row, int index)? onRowTap;

  @override
  State<GbDataTableView> createState() => _GbDataTableViewState();
}

class _GbDataTableViewState extends State<GbDataTableView> {
  String? _sortKey;
  bool _sortAsc = true;

  List<Map<String, Object?>> get _sortedRows {
    if (_sortKey == null) return widget.rows;
    final key = _sortKey!;
    final copy = List<Map<String, Object?>>.from(widget.rows);
    copy.sort((a, b) {
      final av = a[key];
      final bv = b[key];
      final an = av is num ? av : num.tryParse(av?.toString() ?? '');
      final bn = bv is num ? bv : num.tryParse(bv?.toString() ?? '');
      final cmp = (an != null && bn != null)
          ? an.compareTo(bn)
          : (av?.toString() ?? '').compareTo(bv?.toString() ?? '');
      return _sortAsc ? cmp : -cmp;
    });
    return copy;
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    if (widget.columns.isEmpty) return const SizedBox.shrink();
    final rows = _sortedRows;

    Widget buildCell(Widget child, GbTableColumn col, {bool isHeader = false}) {
      final align = switch (col.align) {
        TextAlign.right => Alignment.centerRight,
        TextAlign.center => Alignment.center,
        _ => Alignment.centerLeft,
      };
      final cell = Container(
        width: col.width,
        padding: EdgeInsets.symmetric(horizontal: 10, vertical: isHeader ? 9 : 10),
        alignment: align,
        child: child,
      );
      return col.width != null ? cell : Expanded(child: cell);
    }

    final inCard = GbGroupedCardScope.isInside(context);
    final tableRadius = style.scaleRadius(inCard ? 12 : 16);
    final innerTable = ClipRSuperellipse(
      borderRadius: BorderRadius.circular(tableRadius),
      child: LayoutBuilder(
        builder: (_, box) {
            final minNeededW = widget.columns.fold<double>(
              0.0,
              (acc, c) => acc + (c.width ?? 92.0),
            );
            final availW = box.maxWidth.isFinite ? box.maxWidth : minNeededW;
            final needsHScroll = widget.columns.length >= 4 && minNeededW > availW + 4;
            final tableContent = SizedBox(
              width: needsHScroll ? minNeededW : availW,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    color: style.surfaceSecondary.withValues(
                      alpha: style.isDark ? 0.55 : 0.70,
                    ),
                    child: Row(
                      children: [
                        for (final col in widget.columns)
                          buildCell(
                            MouseRegion(
                              cursor: widget.sortable
                                  ? SystemMouseCursors.click
                                  : SystemMouseCursors.basic,
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: widget.sortable
                                    ? () {
                                        HapticFeedback.selectionClick();
                                        setState(() {
                                          if (_sortKey == col.key) {
                                            _sortAsc = !_sortAsc;
                                          } else {
                                            _sortKey = col.key;
                                            _sortAsc = true;
                                          }
                                        });
                                      }
                                    : null,
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Flexible(
                                      child: Text(
                                        col.title,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: style.textStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: _sortKey == col.key
                                              ? style.primary
                                              : style.textSecondary,
                                        ),
                                      ),
                                    ),
                                    if (widget.sortable && _sortKey == col.key) ...[
                                      const SizedBox(width: 3),
                                      Icon(
                                        _sortAsc
                                            ? CupertinoIcons.chevron_up
                                            : CupertinoIcons.chevron_down,
                                        size: 10.5,
                                        color: style.primary,
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                            col,
                            isHeader: true,
                          ),
                      ],
                    ),
                  ),
                  Divider(height: 0.5, thickness: 0.5, color: style.border),
                  if (rows.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 22),
                      child: Center(
                        child: Text(
                          widget.emptyText,
                          style: style.textStyle(
                            fontSize: 13,
                            color: style.textMuted,
                          ),
                        ),
                      ),
                    )
                  else
                    for (var rIdx = 0; rIdx < rows.length; rIdx++) ...[
                      if (rIdx > 0)
                        Divider(
                          height: 0.5,
                          thickness: 0.5,
                          color: style.border.withValues(alpha: 0.75),
                        ),
                      MouseRegion(
                        cursor: widget.onRowTap != null
                            ? SystemMouseCursors.click
                            : SystemMouseCursors.basic,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: widget.onRowTap != null
                              ? () {
                                  HapticFeedback.selectionClick();
                                  widget.onRowTap!(rows[rIdx], rIdx);
                                }
                              : null,
                          child: Container(
                            color: widget.striped && rIdx.isOdd
                                ? (style.isDark
                                    ? Colors.white.withValues(alpha: 0.028)
                                    : Colors.black.withValues(alpha: 0.018))
                                : Colors.transparent,
                            child: Row(
                              children: [
                                for (final col in widget.columns)
                                  buildCell(
                                    Text(
                                      (rows[rIdx][col.key] ?? '').toString(),
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      textAlign: col.align,
                                      style: style.textStyle(
                                        fontSize: 13,
                                        fontFeatures: const [FontFeature.tabularFigures()],
                                        color: style.text,
                                      ),
                                    ),
                                    col,
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                ],
              ),
            );
            if (!needsHScroll) return tableContent;
            return GrassBagEdgeFadeMask(
              fadeEnd: true,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                physics: const BouncingScrollPhysics(),
                child: tableContent,
              ),
            );
          },
        ),
      );
    if (inCard) {
      return Container(
        decoration: ShapeDecoration(
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(tableRadius),
            side: BorderSide(
              color: style.border.withValues(alpha: 0.75),
              width: style.borderWidth,
            ),
          ),
        ),
        child: innerTable,
      );
    }
    return GrassBagNeutralGlassCard(
      borderRadius: tableRadius,
      padding: EdgeInsets.zero,
      child: innerTable,
    );
  }
}

// ---------------------------------------------------------------------------
// 14. Dynamic Island / Lock Screen Live Activity Preview Card
// ---------------------------------------------------------------------------

class GbLiveActivityCard extends StatelessWidget {
  const GbLiveActivityCard({
    super.key,
    required this.title,
    this.subtitle,
    this.leadingText,
    this.trailingText,
    this.badge,
    this.progress,
    this.accent,
    this.icon = CupertinoIcons.sparkles,
    this.compact = false,
  });

  final String title;
  final String? subtitle;
  final String? leadingText;
  final String? trailingText;
  final String? badge;
  final double? progress;
  final Color? accent;
  final IconData icon;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final accentColor = accent ?? style.primary;
    final darkAccentFg = Color.lerp(accentColor, Colors.white, 0.24)!;

    if (compact) {
      return Center(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8.5),
          decoration: ShapeDecoration(
            color: const Color(0xFF0E131D),
            shape: StadiumBorder(
              side: BorderSide(color: Colors.white.withValues(alpha: 0.14), width: 0.5),
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15.5, color: darkAccentFg),
              const SizedBox(width: 8),
              Text(
                leadingText?.isNotEmpty == true ? leadingText! : title,
                style: style.textStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.15,
                  color: Colors.white,
                ),
              ),
              if (trailingText != null && trailingText!.isNotEmpty) ...[
                const SizedBox(width: 18),
                Text(
                  trailingText!,
                  style: style.textStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: darkAccentFg,
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(15),
      decoration: ShapeDecoration(
        color: const Color(0xFF141B27),
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(style.scaleRadius(24)),
          side: BorderSide(color: Colors.white.withValues(alpha: 0.12), width: 0.5),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Container(
                width: 36,
                height: 36,
                alignment: Alignment.center,
                decoration: ShapeDecoration(
                  color: accentColor.withValues(alpha: 0.16),
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(style.scaleRadius(11)),
                    side: BorderSide(
                      color: accentColor.withValues(alpha: 0.24),
                      width: 0.5,
                    ),
                  ),
                ),
                child: Icon(icon, size: 17, color: darkAccentFg),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: style.textStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w700,
                        color: Colors.white,
                      ),
                    ),
                    if (subtitle != null && subtitle!.isNotEmpty)
                      Text(
                        subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: style.textStyle(
                          fontSize: 11.5,
                          color: Colors.white.withValues(alpha: 0.65),
                        ),
                      ),
                  ],
                ),
              ),
              if (trailingText != null && trailingText!.isNotEmpty)
                Text(
                  trailingText!,
                  style: style.textStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: darkAccentFg,
                  ),
                )
              else if (badge != null && badge!.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: ShapeDecoration(
                    color: accentColor.withValues(alpha: 0.18),
                    shape: StadiumBorder(
                      side: BorderSide(
                        color: accentColor.withValues(alpha: 0.28),
                        width: 0.5,
                      ),
                    ),
                  ),
                  child: Text(
                    badge!,
                    style: style.textStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: darkAccentFg,
                    ),
                  ),
                ),
            ],
          ),
          if (progress != null) ...[
            const SizedBox(height: 12),
            TweenAnimationBuilder<double>(
              tween: Tween<double>(end: progress!.clamp(0.0, 1.0)),
              duration: const Duration(milliseconds: 300),
              curve: Curves.easeOutCubic,
              builder: (_, v, __) => GrassBagProgressBar(
                value: v,
                height: 6,
                trackColor: Colors.white.withValues(alpha: 0.14),
                color: darkAccentFg,
              ),
            ),
          ],
          if (leadingText != null && leadingText!.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              leadingText!,
              style: style.textStyle(
                fontSize: 11.5,
                color: Colors.white.withValues(alpha: 0.72),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 15. SwiftUI Gradient View (`LinearGradient` / `RadialGradient` / `AngularGradient`)
// ---------------------------------------------------------------------------

class GbGradientBox extends StatelessWidget {
  const GbGradientBox({
    super.key,
    required this.colors,
    this.kind = 'linear',
    this.begin = Alignment.topLeft,
    this.end = Alignment.bottomRight,
    this.width,
    this.height,
    this.cornerRadius = 14.0,
    this.child,
  });

  final List<Color> colors;
  /// `linear` | `radial` | `angular`
  final String kind;
  final AlignmentGeometry begin;
  final AlignmentGeometry end;
  final double? width;
  final double? height;
  final double cornerRadius;
  final Widget? child;

  static Alignment parseUnitPoint(Object? raw, {Alignment fallback = Alignment.topLeft}) {
    if (raw is Map) {
      final x = (raw['x'] is num) ? (raw['x'] as num).toDouble() : null;
      final y = (raw['y'] is num) ? (raw['y'] as num).toDouble() : null;
      if (x != null && y != null) {
        return Alignment((x.clamp(0.0, 1.0) * 2.0) - 1.0, (y.clamp(0.0, 1.0) * 2.0) - 1.0);
      }
    }
    final s = raw?.toString().trim().toLowerCase() ?? '';
    return switch (s) {
      'top' => Alignment.topCenter,
      'bottom' => Alignment.bottomCenter,
      'leading' || 'left' => Alignment.centerLeft,
      'trailing' || 'right' => Alignment.centerRight,
      'topleading' || 'topleft' => Alignment.topLeft,
      'toptrailing' || 'topright' => Alignment.topRight,
      'bottomleading' || 'bottomleft' => Alignment.bottomLeft,
      'bottomtrailing' || 'bottomright' => Alignment.bottomRight,
      'center' => Alignment.center,
      _ => fallback,
    };
  }

  static Gradient buildGradient({
    required List<Color> colors,
    List<double>? stops,
    String kind = 'linear',
    AlignmentGeometry begin = Alignment.topLeft,
    AlignmentGeometry end = Alignment.bottomRight,
  }) {
    final safeColors = colors.length >= 2
        ? colors
        : (colors.length == 1
            ? [colors.first, colors.first.withValues(alpha: 0.6)]
            : const [Color(0xFF14B8A6), Color(0xFF3B82F6)]);
    final safeStops = (stops != null && stops.length == safeColors.length) ? stops : null;
    return switch (kind.trim().toLowerCase()) {
      'radial' => RadialGradient(colors: safeColors, stops: safeStops, radius: 0.85),
      'angular' || 'sweep' => SweepGradient(colors: safeColors, stops: safeStops),
      _ => LinearGradient(colors: safeColors, stops: safeStops, begin: begin, end: end),
    };
  }

  @override
  Widget build(BuildContext context) {
    final dec = BoxDecoration(
      gradient: buildGradient(colors: colors, kind: kind, begin: begin, end: end),
      borderRadius: cornerRadius > 0 ? BorderRadius.circular(cornerRadius) : null,
    );
    if (child != null || height != null) {
      return Container(
        width: width,
        height: child == null ? height : null,
        constraints: (child != null && height != null)
            ? BoxConstraints(minHeight: height!)
            : null,
        alignment: child != null ? Alignment.centerLeft : null,
        decoration: dec,
        child: child,
      );
    }
    return LayoutBuilder(
      builder: (_, box) {
        final h = (box.hasBoundedHeight && box.maxHeight > 0) ? box.maxHeight : 64.0;
        return Container(
          width: width ?? (box.hasBoundedWidth ? box.maxWidth : null),
          height: h,
          decoration: dec,
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// 16. Live Ticking Timer Text (`<TimerText />` / `<Text timerInterval={...} />`)
// ---------------------------------------------------------------------------

class GbCountdownTimerText extends StatefulWidget {
  const GbCountdownTimerText({
    super.key,
    required this.targetDate,
    this.mode = 'countdown',
    this.style,
    this.onComplete,
  });

  final DateTime targetDate;
  /// `countdown` | `countup` | `clock`
  final String mode;
  final TextStyle? style;
  final VoidCallback? onComplete;

  @override
  State<GbCountdownTimerText> createState() => _GbCountdownTimerTextState();
}

class _GbCountdownTimerTextState extends State<GbCountdownTimerText> {
  Timer? _timer;
  bool _completedFired = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted) return;
      if (widget.mode == 'countdown' &&
          !_completedFired &&
          !DateTime.now().isBefore(widget.targetDate)) {
        _completedFired = true;
        widget.onComplete?.call();
      }
      setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  String _format() {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    if (widget.mode == 'clock') {
      return '${two(now.hour)}:${two(now.minute)}:${two(now.second)}';
    }
    final diff = widget.mode == 'countup'
        ? now.difference(widget.targetDate)
        : widget.targetDate.difference(now);
    final secs = diff.inSeconds < 0 ? 0 : diff.inSeconds;
    final h = secs ~/ 3600;
    final m = (secs % 3600) ~/ 60;
    final s = secs % 60;
    return h > 0 ? '${two(h)}:${two(m)}:${two(s)}' : '${two(m)}:${two(s)}';
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final baseStyle = widget.style ??
        style.textStyle(
          fontSize: 16,
          fontWeight: FontWeight.w700,
          color: style.text,
        );
    return Text(
      _format(),
      style: baseStyle.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
    );
  }
}

// ---------------------------------------------------------------------------
// 17. Interactive Apple HIG Star Rating (`<RatingStars />`)
// ---------------------------------------------------------------------------

class GbRatingStars extends StatelessWidget {
  const GbRatingStars({
    super.key,
    required this.value,
    this.max = 5,
    this.size = 24.0,
    this.color,
    this.onChanged,
  });

  final int value;
  final int max;
  final double size;
  final Color? color;
  final ValueChanged<int>? onChanged;

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final starColor = color ?? style.warn;
    final count = max.clamp(1, 10);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 1; i <= count; i++)
          MouseRegion(
            cursor: onChanged != null ? SystemMouseCursors.click : SystemMouseCursors.basic,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onChanged != null
                  ? () {
                      HapticFeedback.selectionClick();
                      onChanged!(i);
                    }
                  : null,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2.5, vertical: 4),
                child: Icon(
                  i <= value ? CupertinoIcons.star_fill : CupertinoIcons.star,
                  size: size,
                  color: i <= value
                      ? starColor
                      : style.textMuted.withValues(alpha: 0.45),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
