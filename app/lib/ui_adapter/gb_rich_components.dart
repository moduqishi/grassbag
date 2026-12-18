import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/native_bridge.dart';
import '../theme/grassbag_glass.dart';
import '../theme/grassbag_ios27_primitives.dart';
import '../theme/grassbag_theme.dart';
import '../ui/common/grassbag_sheets.dart';
import 'mini_app_theme.dart';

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
      var tempIdx = options.indexWhere((o) => o.value == selectedValue);
      if (tempIdx < 0) tempIdx = 0;
      await showGrassBagSheet<void>(
        context,
        title: title?.isNotEmpty == true ? title! : '选择选项',
        icon: CupertinoIcons.chevron_up_chevron_down,
        bodyBuilder: (sheetCtx) {
          final st = GrassBagTokens.of(sheetCtx);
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
                    scrollController: FixedExtentScrollController(initialItem: tempIdx),
                    itemExtent: 38,
                    magnification: 1.08,
                    useMagnifier: true,
                    onSelectedItemChanged: (idx) {
                      HapticFeedback.selectionClick();
                      tempIdx = idx;
                    },
                    children: [
                      for (final o in options)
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
                tier: tier,
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  onChanged?.call(options[tempIdx].value);
                },
              ),
            ],
          );
        },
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
      return SizedBox(
        height: 160,
        child: CupertinoTheme(
          data: CupertinoThemeData(
            brightness: iosStyle.isDark ? Brightness.dark : Brightness.light,
          ),
          child: CupertinoPicker(
            scrollController: FixedExtentScrollController(
              initialItem: selectedIdx >= 0 ? selectedIdx : 0,
            ),
            itemExtent: 36,
            magnification: 1.06,
            useMagnifier: true,
            onSelectedItemChanged: onChanged != null
                ? (idx) {
                    HapticFeedback.selectionClick();
                    onChanged!(options[idx].value);
                  }
                : null,
            children: [
              for (final o in options)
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
                                    width: 38,
                                    height: 38,
                                    decoration: BoxDecoration(
                                      color: sw.color,
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: sw.hex.toUpperCase() == activeUpper
                                            ? t.text
                                            : Colors.white.withValues(alpha: 0.30),
                                        width: sw.hex.toUpperCase() == activeUpper ? 2.5 : 1.0,
                                      ),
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
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          color: preview,
                          shape: BoxShape.circle,
                          border: Border.all(color: t.sep, width: 1),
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

class GbChartDatum {
  const GbChartDatum({
    required this.label,
    required this.value,
    this.color,
  });

  final String label;
  final double value;
  final Color? color;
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
  });

  final List<GbChartDatum> data;
  /// `bar` | `line` | `area` | `pie` | `donut` | `point`
  final String kind;
  final String? title;
  final double height;
  final Color? accent;
  final double? ruleValue;
  final String? ruleLabel;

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

  String _fmt(double v) => v == v.roundToDouble() ? '${v.round()}' : v.toStringAsFixed(1);

  void _toggleSelect(int idx) {
    HapticFeedback.selectionClick();
    setState(() => _selectedIdx = (_selectedIdx == idx) ? null : idx);
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final data = widget.data;
    if (data.isEmpty) return const SizedBox.shrink();
    final baseColor = widget.accent ?? style.primary;
    final normKind = widget.kind.trim().toLowerCase();
    final activeIdx = (_selectedIdx != null && _selectedIdx! < data.length) ? _selectedIdx : null;
    final totalSum = data.fold<double>(0.0, (sum, d) => sum + d.value.abs());
    final inCard = GbGroupedCardScope.isInside(context);
    final defaultFontFamily =
        style.fontFamily ?? DefaultTextStyle.of(context).style.fontFamily;

    final chartBody = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
          if ((widget.title != null && widget.title!.isNotEmpty) || activeIdx != null) ...[
            Row(
              children: [
                if (widget.title != null && widget.title!.isNotEmpty)
                  Expanded(
                    child: Text(
                      widget.title!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: style.textStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: style.text,
                      ),
                    ),
                  )
                else
                  const Spacer(),
                if (activeIdx != null)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                    decoration: ShapeDecoration(
                      color: (data[activeIdx].color ?? baseColor)
                          .withValues(alpha: style.isDark ? 0.24 : 0.14),
                      shape: const StadiumBorder(),
                    ),
                    child: Text(
                      (normKind == 'pie' || normKind == 'donut') && totalSum > 0
                          ? '${data[activeIdx].label} · ${_fmt(data[activeIdx].value)} (${(data[activeIdx].value.abs() / totalSum * 100).toStringAsFixed(1)}%)'
                          : '${data[activeIdx].label} · ${_fmt(data[activeIdx].value)}',
                      style: style.textStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: data[activeIdx].color ?? baseColor,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 10),
          ],
          if (normKind == 'pie' || normKind == 'donut')
            Row(
              children: [
                SizedBox(
                  width: math.min(widget.height, 140),
                  height: math.min(widget.height, 140),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Positioned.fill(
                        child: CustomPaint(
                          painter: _PieChartPainter(
                            data: data,
                            palette: GbMiniChartView._palette,
                            donut: normKind == 'donut',
                            holeColor: style.surfaceSolid,
                            selectedIndex: activeIdx,
                          ),
                        ),
                      ),
                      if (normKind == 'donut')
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                activeIdx != null ? _fmt(data[activeIdx].value) : _fmt(totalSum),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: style.textStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.3,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                  color: activeIdx != null
                                      ? (data[activeIdx].color ??
                                          GbMiniChartView._palette[
                                              activeIdx % GbMiniChartView._palette.length])
                                      : style.text,
                                ),
                              ),
                              Text(
                                activeIdx != null ? data[activeIdx].label : '总计',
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
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < data.length; i++)
                        MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => _toggleSelect(i),
                            child: AnimatedContainer(
                              duration: const Duration(milliseconds: 140),
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3.5),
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
                                      color: data[i].color ??
                                          GbMiniChartView._palette[i % GbMiniChartView._palette.length],
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                  const SizedBox(width: 7),
                                  Expanded(
                                    child: Text(
                                      data[i].label,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: style.textStyle(
                                        fontSize: 12,
                                        fontWeight: activeIdx == i ? FontWeight.w600 : FontWeight.w400,
                                        color: activeIdx == i ? style.text : style.textSecondary,
                                      ),
                                    ),
                                  ),
                                  Text(
                                    _fmt(data[i].value),
                                    style: style.textStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      fontFeatures: const [FontFeature.tabularFigures()],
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
          else if (normKind == 'line' || normKind == 'area' || normKind == 'point') ...[
            LayoutBuilder(
              builder: (_, box) {
                final chartH = math.max(80.0, widget.height - 34);
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapUp: (details) {
                    if (data.length <= 1) {
                      _toggleSelect(0);
                      return;
                    }
                    final frac = (details.localPosition.dx / math.max(1.0, box.maxWidth)).clamp(0.0, 1.0);
                    final idx = (frac * (data.length - 1)).round().clamp(0, data.length - 1);
                    _toggleSelect(idx);
                  },
                  child: SizedBox(
                    height: chartH,
                    width: double.infinity,
                    child: CustomPaint(
                      painter: _SeriesChartPainter(
                        data: data,
                        color: baseColor,
                        gridColor: style.border.withValues(alpha: 0.75),
                        axisLabelColor: style.textMuted,
                        fontFamily: defaultFontFamily,
                        ruleColor: style.warn,
                        kind: normKind,
                        selectedIndex: activeIdx,
                        ruleValue: widget.ruleValue,
                        ruleLabel: widget.ruleLabel,
                      ),
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                for (var i = 0; i < data.length && i < 7; i++)
                  Flexible(
                    child: Text(
                      data[i].label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: style.textStyle(
                        fontSize: 10.5,
                        fontWeight: activeIdx == i ? FontWeight.w700 : FontWeight.w400,
                        color: activeIdx == i ? baseColor : style.textMuted,
                      ),
                    ),
                  ),
              ],
            ),
          ] else
            SizedBox(
              height: widget.height,
              child: LayoutBuilder(
                builder: (_, box) {
                  final maxDataVal = data.map((d) => d.value.abs()).fold<double>(0.0, math.max);
                  final maxVal = widget.ruleValue != null
                      ? math.max(maxDataVal, widget.ruleValue!.abs())
                      : maxDataVal;
                  final safeMax = maxVal <= 0 ? 1.0 : maxVal;
                  final barAreaHeight = math.max(40.0, box.maxHeight - 40.0);
                  final ruleBottomOffset = widget.ruleValue != null
                      ? 22.0 + ((widget.ruleValue!.abs() / safeMax).clamp(0.0, 1.0) * barAreaHeight)
                      : null;

                  return Stack(
                    children: [
                      // Subtle horizontal guide lines
                      Positioned.fill(
                        bottom: 22,
                        top: 18,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            for (var g = 0; g < 3; g++)
                              Divider(
                                height: 1,
                                thickness: 0.5,
                                color: style.border.withValues(alpha: 0.65),
                              ),
                          ],
                        ),
                      ),
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          for (var i = 0; i < data.length; i++)
                            Expanded(
                              child: MouseRegion(
                                cursor: SystemMouseCursors.click,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () => _toggleSelect(i),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 4),
                                    child: Column(
                                      mainAxisAlignment: MainAxisAlignment.end,
                                      children: [
                                        Text(
                                          _fmt(data[i].value),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: style.textStyle(
                                            fontSize: 10.5,
                                            fontWeight: activeIdx == i ? FontWeight.w800 : FontWeight.w600,
                                            fontFeatures: const [FontFeature.tabularFigures()],
                                            color: activeIdx == i
                                                ? (data[i].color ?? baseColor)
                                                : style.textSecondary,
                                          ),
                                        ),
                                        const SizedBox(height: 4),
                                        Expanded(
                                          child: Align(
                                            alignment: Alignment.bottomCenter,
                                            child: TweenAnimationBuilder<double>(
                                              tween: Tween<double>(
                                                end: (data[i].value.abs() / safeMax).clamp(0.06, 1.0),
                                              ),
                                              duration: const Duration(milliseconds: 280),
                                              curve: Curves.easeOutCubic,
                                              builder: (_, animH, __) {
                                                final barColor = data[i].color ?? baseColor;
                                                final dimmed = activeIdx != null && activeIdx != i;
                                                return FractionallySizedBox(
                                                  heightFactor: animH,
                                                  widthFactor: activeIdx == i ? 0.80 : 0.72,
                                                  child: AnimatedOpacity(
                                                    duration: const Duration(milliseconds: 140),
                                                    opacity: dimmed ? 0.42 : 1.0,
                                                    child: DecoratedBox(
                                                      decoration: BoxDecoration(
                                                        gradient: LinearGradient(
                                                          begin: Alignment.topCenter,
                                                          end: Alignment.bottomCenter,
                                                          colors: [
                                                            Color.lerp(barColor, Colors.white, 0.14)!,
                                                            barColor,
                                                          ],
                                                        ),
                                                        borderRadius: BorderRadius.vertical(
                                                          top: Radius.circular(
                                                            style.scaleRadius(6.5, min: 3.0, max: 10.0),
                                                          ),
                                                          bottom: const Radius.circular(2.5),
                                                        ),
                                                      ),
                                                    ),
                                                  ),
                                                );
                                              },
                                            ),
                                          ),
                                        ),
                                        const SizedBox(height: 6),
                                        Text(
                                          data[i].label,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: style.textStyle(
                                            fontSize: 10.5,
                                            fontWeight: activeIdx == i ? FontWeight.w700 : FontWeight.w400,
                                            color: activeIdx == i ? style.text : style.textMuted,
                                          ),
                                        ),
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
                          bottom: ruleBottomOffset.clamp(22.0, box.maxHeight - 18.0),
                          child: IgnorePointer(
                            child: Row(
                              children: [
                                Expanded(
                                  child: Container(
                                    height: 1.3,
                                    color: style.warn.withValues(alpha: 0.85),
                                  ),
                                ),
                                if (widget.ruleLabel != null && widget.ruleLabel!.isNotEmpty)
                                  Container(
                                    margin: const EdgeInsets.only(left: 4),
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                    decoration: BoxDecoration(
                                      color: style.surfaceSolid.withValues(alpha: 0.94),
                                      borderRadius: BorderRadius.circular(6),
                                      border: Border.all(
                                        color: style.warn.withValues(alpha: 0.65),
                                        width: 0.7,
                                      ),
                                    ),
                                    child: Text(
                                      widget.ruleLabel!,
                                      style: style.textStyle(
                                        fontSize: 9.5,
                                        fontWeight: FontWeight.w700,
                                        color: style.warn,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
        ],
      );

    if (inCard) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: chartBody,
      );
    }
    return GrassBagNeutralGlassCard(
      borderRadius: style.scaleRadius(18),
      padding: const EdgeInsets.all(14),
      child: chartBody,
    );
  }
}

class _SeriesChartPainter extends CustomPainter {
  const _SeriesChartPainter({
    required this.data,
    required this.color,
    required this.gridColor,
    required this.axisLabelColor,
    this.fontFamily,
    required this.ruleColor,
    required this.kind,
    this.selectedIndex,
    this.ruleValue,
    this.ruleLabel,
  });

  final List<GbChartDatum> data;
  final Color color;
  final Color gridColor;
  final Color axisLabelColor;
  final String? fontFamily;
  final Color ruleColor;
  final String kind;
  final int? selectedIndex;
  final double? ruleValue;
  final String? ruleLabel;

  @override
  void paint(Canvas canvas, Size size) {
    if (data.isEmpty || size.width <= 4 || size.height <= 4) return;
    final vals = [for (final d in data) d.value];
    var minV = vals.reduce(math.min);
    var maxV = vals.reduce(math.max);
    if (ruleValue != null) {
      minV = math.min(minV, ruleValue!);
      maxV = math.max(maxV, ruleValue!);
    }
    final range = (maxV - minV).abs() < 1e-9 ? 1.0 : (maxV - minV);
    const padY = 12.0;
    const padX = 6.0;
    const rightAxisGutter = 32.0;
    final usableH = math.max(1.0, size.height - padY * 2);
    final plotW = math.max(24.0, size.width - padX - rightAxisGutter);

    // Apple Swift Charts subtle dashed horizontal grid lines + trailing scale labels
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 0.6;
    for (var i = 0; i <= 2; i++) {
      final y = padY + (i / 2) * usableH;
      for (double x = 0; x < plotW + padX; x += 6) {
        canvas.drawLine(Offset(x, y), Offset(math.min(x + 3.0, plotW + padX), y), gridPaint);
      }
      final tickVal = maxV - (i / 2) * range;
      final tickText = tickVal == tickVal.roundToDouble()
          ? '${tickVal.round()}'
          : tickVal.toStringAsFixed(1);
      final tp = TextPainter(
        text: TextSpan(
          text: tickText,
          style: TextStyle(
            fontFamily: fontFamily,
            fontSize: 10,
            fontWeight: FontWeight.w500,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: axisLabelColor,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(size.width - tp.width, (y - tp.height * 0.5).clamp(0.0, size.height - tp.height)));
    }

    // Optional RuleMark reference line
    if (ruleValue != null) {
      final normR = ((ruleValue! - minV) / range).clamp(0.0, 1.0);
      final ry = padY + (1.0 - normR) * usableH;
      final rulePaint = Paint()
        ..color = ruleColor.withValues(alpha: 0.85)
        ..strokeWidth = 1.4;
      for (double x = 0; x < plotW + padX; x += 8) {
        canvas.drawLine(Offset(x, ry), Offset(math.min(x + 4.5, plotW + padX), ry), rulePaint);
      }
    }

    final pts = <Offset>[];
    for (var i = 0; i < data.length; i++) {
      final x = data.length == 1
          ? padX + plotW / 2
          : padX + (i / (data.length - 1)) * plotW;
      final norm = ((data[i].value - minV) / range).clamp(0.0, 1.0);
      final y = padY + (1.0 - norm) * usableH;
      pts.add(Offset(x, y));
    }

    if (kind != 'point') {
      final path = Path()..moveTo(pts.first.dx, pts.first.dy);
      for (var i = 1; i < pts.length; i++) {
        final prev = pts[i - 1];
        final cur = pts[i];
        final midX = (prev.dx + cur.dx) / 2;
        path.cubicTo(midX, prev.dy, midX, cur.dy, cur.dx, cur.dy);
      }
      if (kind == 'area' && pts.length >= 2) {
        final area = Path.from(path)
          ..lineTo(pts.last.dx, size.height)
          ..lineTo(pts.first.dx, size.height)
          ..close();
        final fillPaint = Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [color.withValues(alpha: 0.30), color.withValues(alpha: 0.0)],
          ).createShader(Rect.fromLTWH(0, 0, size.width, size.height));
        canvas.drawPath(area, fillPaint);
      }
      final linePaint = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.2
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;
      canvas.drawPath(path, linePaint);
    }

    for (var i = 0; i < pts.length; i++) {
      final ptColor = data[i].color ?? color;
      final isSel = selectedIndex == i;
      if (isSel) {
        // Vertical Swift Charts selection rule hairline
        final guidePaint = Paint()
          ..color = ptColor.withValues(alpha: 0.45)
          ..strokeWidth = 1.0;
        canvas.drawLine(
          Offset(pts[i].dx, padY),
          Offset(pts[i].dx, size.height - 2),
          guidePaint,
        );
      }
      if (kind == 'point' || isSel || i == pts.length - 1) {
        if (isSel) {
          canvas.drawCircle(pts[i], 8.0, Paint()..color = ptColor.withValues(alpha: 0.22));
        }
        canvas.drawCircle(pts[i], isSel ? 5.0 : (kind == 'point' ? 4.2 : 3.4), Paint()..color = ptColor);
        if (isSel) {
          canvas.drawCircle(pts[i], 2.2, Paint()..color = Colors.white);
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SeriesChartPainter old) =>
      old.data != data ||
      old.color != color ||
      old.kind != kind ||
      old.selectedIndex != selectedIndex ||
      old.ruleValue != ruleValue;
}

class _PieChartPainter extends CustomPainter {
  const _PieChartPainter({
    required this.data,
    required this.palette,
    required this.donut,
    required this.holeColor,
    this.selectedIndex,
  });

  final List<GbChartDatum> data;
  final List<Color> palette;
  final bool donut;
  final Color holeColor;
  final int? selectedIndex;

  @override
  void paint(Canvas canvas, Size size) {
    final total = data.fold<double>(0.0, (sum, d) => sum + d.value.abs());
    if (total <= 0) return;
    final center = Offset(size.width / 2, size.height / 2);
    final baseRadius = math.min(size.width, size.height) / 2 - 5;
    var start = -math.pi / 2;
    for (var i = 0; i < data.length; i++) {
      final sweep = (data[i].value.abs() / total) * math.pi * 2;
      final isSel = selectedIndex == i;
      final r = isSel ? baseRadius + 4.0 : baseRadius;
      final rect = Rect.fromCircle(center: center, radius: r);
      final baseColor = data[i].color ?? palette[i % palette.length];
      final paint = Paint()
        ..color = (selectedIndex != null && !isSel) ? baseColor.withValues(alpha: 0.45) : baseColor
        ..style = PaintingStyle.fill;
      canvas.drawArc(rect, start, sweep, true, paint);
      start += sweep;
    }
    if (donut) {
      canvas.drawCircle(center, baseRadius * 0.56, Paint()..color = holeColor);
    }
  }

  @override
  bool shouldRepaint(covariant _PieChartPainter old) =>
      old.data != data ||
      old.donut != donut ||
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
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: bg.withValues(alpha: style.isDark ? 0.18 : 0.11),
              shape: BoxShape.circle,
              border: Border.all(
                color: bg.withValues(alpha: style.isDark ? 0.28 : 0.20),
                width: style.borderWidth,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: (imageUrl != null && imageUrl!.trim().isNotEmpty)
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
// 12. 2D Immediate-Mode Canvas Surface (`<Canvas />`)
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
    return ClipRSuperellipse(
      borderRadius: BorderRadius.circular(resolvedR),
      child: Container(
        width: width ?? double.infinity,
        height: height,
        decoration: ShapeDecoration(
          color: backgroundColor ?? style.surfaceSolid,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(resolvedR),
            side: BorderSide(color: style.border, width: style.borderWidth),
          ),
        ),
        child: CustomPaint(
          painter: _GbCanvasPainter(
            commands: commands,
            defaultColor: style.primary,
            defaultTextColor: style.text,
          ),
        ),
      ),
    );
  }
}

class _GbCanvasPainter extends CustomPainter {
  const _GbCanvasPainter({
    required this.commands,
    required this.defaultColor,
    required this.defaultTextColor,
  });

  final List<Map<String, dynamic>> commands;
  final Color defaultColor;
  final Color defaultTextColor;

  static double _d(Object? v, [double fallback = 0.0]) {
    if (v is num) return v.toDouble();
    if (v is String) return double.tryParse(v.trim()) ?? fallback;
    return fallback;
  }

  static Color _c(Object? v, Color fallback) {
    if (v is Color) return v;
    if (v is String && v.trim().isNotEmpty) {
      final s = v.trim().toLowerCase();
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

  @override
  void paint(Canvas canvas, Size size) {
    var fillColor = defaultColor;
    var strokeColor = defaultColor;
    var lineWidth = 2.0;
    var alpha = 1.0;
    Path? activePath;

    Paint makeFill(Object? overrideColor) => Paint()
      ..color = _c(overrideColor, fillColor).withValues(alpha: alpha)
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    Paint makeStroke(Object? overrideColor, Object? overrideWidth) => Paint()
      ..color = _c(overrideColor, strokeColor).withValues(alpha: alpha)
      ..style = PaintingStyle.stroke
      ..strokeWidth = _d(overrideWidth, lineWidth)
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round
      ..isAntiAlias = true;

    for (final cmd in commands) {
      final op = (cmd['op'] ?? cmd['type'] ?? '').toString().trim().toLowerCase();
      switch (op) {
        case 'setfill' || 'fillstyle':
          fillColor = _c(cmd['color'], fillColor);
        case 'setstroke' || 'strokestyle':
          strokeColor = _c(cmd['color'], strokeColor);
        case 'setlinewidth' || 'linewidth':
          lineWidth = _d(cmd['width'], lineWidth).clamp(0.5, 48.0);
        case 'setalpha' || 'alpha':
          alpha = _d(cmd['alpha'], 1.0).clamp(0.0, 1.0);
        case 'clear':
          canvas.drawRect(
            Offset.zero & size,
            Paint()..color = _c(cmd['color'], Colors.transparent),
          );
        case 'fillrect' || 'rect':
          canvas.drawRect(
            Rect.fromLTWH(_d(cmd['x']), _d(cmd['y']), _d(cmd['w'] ?? cmd['width']), _d(cmd['h'] ?? cmd['height'])),
            makeFill(cmd['color']),
          );
        case 'strokerect':
          canvas.drawRect(
            Rect.fromLTWH(_d(cmd['x']), _d(cmd['y']), _d(cmd['w'] ?? cmd['width']), _d(cmd['h'] ?? cmd['height'])),
            makeStroke(cmd['color'], cmd['lineWidth']),
          );
        case 'fillroundedrect' || 'rrect':
          final r = Radius.circular(_d(cmd['radius'] ?? cmd['cornerRadius'], 8));
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(_d(cmd['x']), _d(cmd['y']), _d(cmd['w'] ?? cmd['width']), _d(cmd['h'] ?? cmd['height'])),
              r,
            ),
            makeFill(cmd['color']),
          );
        case 'strokeroundedrect':
          final r = Radius.circular(_d(cmd['radius'] ?? cmd['cornerRadius'], 8));
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              Rect.fromLTWH(_d(cmd['x']), _d(cmd['y']), _d(cmd['w'] ?? cmd['width']), _d(cmd['h'] ?? cmd['height'])),
              r,
            ),
            makeStroke(cmd['color'], cmd['lineWidth']),
          );
        case 'fillcircle' || 'circle':
          canvas.drawCircle(
            Offset(_d(cmd['cx'] ?? cmd['x']), _d(cmd['cy'] ?? cmd['y'])),
            _d(cmd['r'] ?? cmd['radius'], 12),
            makeFill(cmd['color']),
          );
        case 'strokecircle':
          canvas.drawCircle(
            Offset(_d(cmd['cx'] ?? cmd['x']), _d(cmd['cy'] ?? cmd['y'])),
            _d(cmd['r'] ?? cmd['radius'], 12),
            makeStroke(cmd['color'], cmd['lineWidth']),
          );
        case 'line' || 'drawline':
          canvas.drawLine(
            Offset(_d(cmd['x1']), _d(cmd['y1'])),
            Offset(_d(cmd['x2']), _d(cmd['y2'])),
            makeStroke(cmd['color'], cmd['lineWidth']),
          );
        case 'arc' || 'drawarc':
          final r = _d(cmd['r'] ?? cmd['radius'], 24);
          final rect = Rect.fromCircle(
            center: Offset(_d(cmd['cx'] ?? cmd['x']), _d(cmd['cy'] ?? cmd['y'])),
            radius: r,
          );
          final start = _d(cmd['startAngle']);
          final sweep = _d(cmd['sweepAngle'], math.pi);
          final useFill = cmd['fill'] == true;
          canvas.drawArc(
            rect,
            start,
            sweep,
            useFill,
            useFill ? makeFill(cmd['color']) : makeStroke(cmd['color'], cmd['lineWidth']),
          );
        case 'beginpath':
          activePath = Path();
        case 'moveto':
          activePath ??= Path();
          activePath.moveTo(_d(cmd['x']), _d(cmd['y']));
        case 'lineto':
          activePath ??= Path();
          activePath.lineTo(_d(cmd['x']), _d(cmd['y']));
        case 'quadto':
          activePath ??= Path();
          activePath.quadraticBezierTo(_d(cmd['cx']), _d(cmd['cy']), _d(cmd['x']), _d(cmd['y']));
        case 'closepath':
          activePath?.close();
        case 'fillpath':
          if (activePath != null) canvas.drawPath(activePath, makeFill(cmd['color']));
        case 'strokepath':
          if (activePath != null) canvas.drawPath(activePath, makeStroke(cmd['color'], cmd['lineWidth']));
        case 'text' || 'drawtext':
          final text = (cmd['text'] ?? '').toString();
          if (text.isNotEmpty) {
            final tp = TextPainter(
              text: TextSpan(
                text: text,
                style: TextStyle(
                  fontSize: _d(cmd['fontSize'] ?? cmd['size'], 13),
                  fontWeight: cmd['bold'] == true ? FontWeight.w700 : FontWeight.w500,
                  color: _c(cmd['color'], defaultTextColor).withValues(alpha: alpha),
                ),
              ),
              textDirection: TextDirection.ltr,
            )..layout(maxWidth: size.width);
            tp.paint(canvas, Offset(_d(cmd['x']), _d(cmd['y'])));
          }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _GbCanvasPainter old) =>
      old.commands != commands || old.defaultColor != defaultColor;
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
