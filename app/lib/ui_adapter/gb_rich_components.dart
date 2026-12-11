import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/native_bridge.dart';
import '../theme/grassbag_glass.dart';
import '../theme/grassbag_theme.dart';
import '../ui/common/grassbag_sheets.dart';

// ---------------------------------------------------------------------------
// 1. Apple HIG Stepper (`- / +` segmented capsule)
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
    final t = GrassBagTokens.of(context);
    final enabled = onChanged != null;
    final canDec = enabled && value - step >= min - 1e-9;
    final canInc = enabled && value + step <= max + 1e-9;

    Widget buildControl() {
      return Container(
        height: 32,
        decoration: BoxDecoration(
          color: t.isDark ? const Color(0x30787880) : const Color(0x16767680),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _StepperHalfButton(
              icon: CupertinoIcons.minus,
              enabled: canDec,
              onTap: () {
                HapticFeedback.selectionClick();
                final next = (value - step).clamp(min, max);
                onChanged?.call(step is int && value is int ? next.round() : next);
              },
            ),
            Container(
              width: 0.6,
              height: 16,
              color: t.sep,
            ),
            _StepperHalfButton(
              icon: CupertinoIcons.plus,
              enabled: canInc,
              onTap: () {
                HapticFeedback.selectionClick();
                final next = (value + step).clamp(min, max);
                onChanged?.call(step is int && value is int ? next.round() : next);
              },
            ),
          ],
        ),
      );
    }

    if (label == null || label!.trim().isEmpty) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            _formatNum(value),
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: t.text,
            ),
          ),
          const SizedBox(width: 10),
          buildControl(),
        ],
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              label!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: t.text),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            _formatNum(value),
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: t.primary,
            ),
          ),
          const SizedBox(width: 10),
          buildControl(),
        ],
      ),
    );
  }
}

class _StepperHalfButton extends StatelessWidget {
  const _StepperHalfButton({
    required this.icon,
    required this.enabled,
    required this.onTap,
  });

  final IconData icon;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        child: SizedBox(
          width: 42,
          height: 32,
          child: Center(
            child: Icon(
              icon,
              size: 14.5,
              color: enabled ? t.text : t.text3.withValues(alpha: 0.45),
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
    final t = GrassBagTokens.of(context);
    final span = max > min ? (max - min) : 1.0;
    final ratio = ((value - min) / span).clamp(0.0, 1.0);
    final accent = color ?? t.primary;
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
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.text),
                  ),
                ),
              Text(
                valText,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: accent,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          GrassBagProgressBar(
            value: ratio,
            height: 7.5,
            trackColor: t.fill2,
            color: accent,
          ),
          if ((minLabel != null && minLabel!.isNotEmpty) ||
              (maxLabel != null && maxLabel!.isNotEmpty)) ...[
            const SizedBox(height: 4),
            Row(
              children: [
                Text(minLabel ?? '', style: TextStyle(fontSize: 10.5, color: t.text3)),
                const Spacer(),
                Text(maxLabel ?? '', style: TextStyle(fontSize: 10.5, color: t.text3)),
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
          child: CustomPaint(
            painter: _GaugeArcPainter(
              ratio: ratio,
              trackColor: t.isDark
                  ? Colors.white.withValues(alpha: 0.12)
                  : Colors.black.withValues(alpha: 0.08),
              fillColor: accent,
              strokeWidth: (size * 0.11).clamp(5.0, 10.0),
            ),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    valText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: (size * 0.23).clamp(12.0, 22.0),
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.4,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: t.text,
                    ),
                  ),
                  if (label != null && label!.isNotEmpty && size >= 68)
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      child: Text(
                        label!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: (size * 0.13).clamp(9.0, 11.5),
                          fontWeight: FontWeight.w500,
                          color: t.text3,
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
            style: TextStyle(fontSize: 11, color: t.text2),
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
      final fillPaint = Paint()
        ..color = fillColor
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

  Future<void> _openPickerSheet(BuildContext context) async {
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
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 180,
                child: CupertinoPicker(
                  scrollController: FixedExtentScrollController(initialItem: tempIdx),
                  itemExtent: 38,
                  onSelectedItemChanged: (idx) => tempIdx = idx,
                  children: [
                    for (final o in options)
                      Center(
                        child: Text(
                          o.label,
                          style: TextStyle(fontSize: 16, color: GrassBagTokens.of(sheetCtx).text),
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              GrassBagPrimaryGlassButton(
                label: '确定',
                height: 40,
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
                    ? GrassBagSquircleIcon(icon: o.icon!, color: t.primary, size: 30, iconSize: 14)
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
    final t = GrassBagTokens.of(context);
    final selectedIdx = options.indexWhere((o) => o.value == selectedValue);
    final activeOpt = selectedIdx >= 0 ? options[selectedIdx] : options.first;

    if (style == 'inline') {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (title != null && title!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 6, left: 2),
              child: Text(
                title!,
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text2),
              ),
            ),
          GrassBagGroupedSection(
            children: [
              for (final o in options)
                GrassBagListTile(
                  title: Text(o.label),
                  subtitle: o.subtitle != null ? Text(o.subtitle!) : null,
                  trailing: o.value == activeOpt.value
                      ? Icon(CupertinoIcons.checkmark_circle_fill, size: 18, color: t.primary)
                      : Icon(CupertinoIcons.circle, size: 18, color: t.text3),
                  onTap: onChanged != null
                      ? () {
                          HapticFeedback.selectionClick();
                          onChanged?.call(o.value);
                        }
                      : null,
                ),
            ],
          ),
        ],
      );
    }

    return GrassBagListTile(
      title: Text(
        title?.isNotEmpty == true ? title! : '选择',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 160),
            child: Text(
              activeOpt.label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: t.primary),
            ),
          ),
          const SizedBox(width: 4),
          Icon(CupertinoIcons.chevron_up_chevron_down, size: 12.5, color: t.text3),
        ],
      ),
      onTap: onChanged != null ? () => unawaited(_openPickerSheet(context)) : null,
    );
  }
}

// ---------------------------------------------------------------------------
// 4. Date & Time Picker Control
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

  String _format() {
    String two(int n) => n.toString().padLeft(2, '0');
    final d = '${value.year}-${two(value.month)}-${two(value.day)}';
    final hm = '${two(value.hour)}:${two(value.minute)}';
    return switch (mode.toLowerCase()) {
      'time' || 'hourandminute' => hm,
      'datetime' || 'dateandtime' => '$d $hm',
      _ => d,
    };
  }

  Future<void> _openSheet(BuildContext context) async {
    if (onChanged == null) return;
    var picked = value;
    final cupMode = switch (mode.toLowerCase()) {
      'time' || 'hourandminute' => CupertinoDatePickerMode.time,
      'datetime' || 'dateandtime' => CupertinoDatePickerMode.dateAndTime,
      _ => CupertinoDatePickerMode.date,
    };
    await showGrassBagSheet<void>(
      context,
      title: title?.isNotEmpty == true ? title! : '选择日期与时间',
      icon: CupertinoIcons.calendar,
      bodyBuilder: (sheetCtx) {
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: 200,
              child: CupertinoDatePicker(
                mode: cupMode,
                use24hFormat: true,
                initialDateTime: value,
                onDateTimeChanged: (dt) => picked = dt,
              ),
            ),
            const SizedBox(height: 10),
            GrassBagPrimaryGlassButton(
              label: '确定',
              height: 40,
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

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagListTile(
      title: Text(title?.isNotEmpty == true ? title! : '日期'),
      trailing: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: t.fill2,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          _format(),
          style: TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: t.primary,
          ),
        ),
      ),
      onTap: onChanged != null ? () => unawaited(_openSheet(context)) : null,
    );
  }
}

// ---------------------------------------------------------------------------
// 5. Color Picker Control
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
    (name: 'Teal', hex: '#14B8A6', color: Color(0xFF14B8A6)),
    (name: 'Blue', hex: '#007AFF', color: Color(0xFF007AFF)),
    (name: 'Indigo', hex: '#5856D6', color: Color(0xFF5856D6)),
    (name: 'Purple', hex: '#AF52DE', color: Color(0xFFAF52DE)),
    (name: 'Pink', hex: '#FF2D55', color: Color(0xFFFF2D55)),
    (name: 'Red', hex: '#FF3B30', color: Color(0xFFFF3B30)),
    (name: 'Orange', hex: '#FF9500', color: Color(0xFFFF9500)),
    (name: 'Yellow', hex: '#FFCC00', color: Color(0xFFFFCC00)),
    (name: 'Green', hex: '#34C759', color: Color(0xFF34C759)),
    (name: 'Slate', hex: '#64748B', color: Color(0xFF64748B)),
  ];

  static Color parseHex(String raw, {Color fallback = const Color(0xFF14B8A6)}) {
    var clean = raw.trim().replaceFirst('#', '');
    if (clean.length == 6) clean = 'FF$clean';
    if (clean.length == 8) {
      final v = int.tryParse(clean, radix: 16);
      if (v != null) return Color(v);
    }
    return fallback;
  }

  Future<void> _openSheet(BuildContext context) async {
    if (onChanged == null) return;
    await showGrassBagSheet<void>(
      context,
      title: title?.isNotEmpty == true ? title! : '选择颜色',
      icon: CupertinoIcons.paintbrush_fill,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        return Wrap(
          spacing: 12,
          runSpacing: 12,
          children: [
            for (final sw in _swatches)
              GestureDetector(
                onTap: () {
                  HapticFeedback.selectionClick();
                  Navigator.of(sheetCtx).pop();
                  onChanged?.call(sw.hex);
                },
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
                          color: sw.hex.toUpperCase() == hexColor.toUpperCase()
                              ? t.text
                              : Colors.white.withValues(alpha: 0.35),
                          width: sw.hex.toUpperCase() == hexColor.toUpperCase() ? 2.5 : 1.0,
                        ),
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(sw.name, style: TextStyle(fontSize: 10.5, color: t.text3)),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final current = parseHex(hexColor, fallback: t.primary);
    return GrassBagListTile(
      title: Text(title?.isNotEmpty == true ? title! : '颜色'),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            hexColor.toUpperCase(),
            style: TextStyle(
              fontSize: 12,
              fontFamily: 'SF Mono',
              fontFamilyFallback: const ['Menlo', 'monospace'],
              color: t.text3,
            ),
          ),
          const SizedBox(width: 8),
          Container(
            width: 24,
            height: 24,
            decoration: BoxDecoration(
              color: current,
              shape: BoxShape.circle,
              border: Border.all(color: t.sep, width: 1),
            ),
          ),
        ],
      ),
      onTap: onChanged != null ? () => unawaited(_openSheet(context)) : null,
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
    this.subtitle,
    this.icon,
    this.initiallyExpanded = false,
    required this.child,
  });

  final String title;
  final String? subtitle;
  final IconData? icon;
  final bool initiallyExpanded;
  final Widget child;

  @override
  State<GbDisclosureGroup> createState() => _GbDisclosureGroupState();
}

class _GbDisclosureGroupState extends State<GbDisclosureGroup> {
  late bool _expanded;

  @override
  void initState() {
    super.initState();
    _expanded = widget.initiallyExpanded;
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return GrassBagCard(
      borderRadius: 18,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              HapticFeedback.selectionClick();
              setState(() => _expanded = !_expanded);
            },
            child: Row(
              children: [
                if (widget.icon != null) ...[
                  Icon(widget.icon, size: 17, color: t.primary),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        widget.title,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: t.text,
                        ),
                      ),
                      if (widget.subtitle != null && widget.subtitle!.isNotEmpty)
                        Text(
                          widget.subtitle!,
                          style: TextStyle(fontSize: 11.5, color: t.text3),
                        ),
                    ],
                  ),
                ),
                AnimatedRotation(
                  turns: _expanded ? 0.25 : 0.0,
                  duration: const Duration(milliseconds: 180),
                  child: Icon(CupertinoIcons.chevron_right, size: 14, color: t.text3),
                ),
              ],
            ),
          ),
          if (_expanded) ...[
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Divider(height: 1, thickness: 0.5, color: t.sep),
            ),
            widget.child,
          ],
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// 7. Apple Pill Search Bar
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

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.value);
  }

  @override
  void didUpdateWidget(covariant GbSearchBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.value != _ctrl.text) {
      _ctrl.value = TextEditingValue(
        text: widget.value,
        selection: TextSelection.collapsed(offset: widget.value.length),
      );
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Container(
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 11),
      decoration: ShapeDecoration(
        color: t.fill2,
        shape: const StadiumBorder(),
      ),
      child: Row(
        children: [
          Icon(CupertinoIcons.search, size: 15, color: t.text3),
          const SizedBox(width: 7),
          Expanded(
            child: TextField(
              controller: _ctrl,
              onChanged: widget.onChanged,
              onSubmitted: widget.onSubmitted,
              style: TextStyle(fontSize: 13.5, color: t.text),
              decoration: InputDecoration.collapsed(
                hintText: widget.placeholder,
                hintStyle: TextStyle(fontSize: 13.5, color: t.text3),
              ),
            ),
          ),
          if (_ctrl.text.isNotEmpty)
            GestureDetector(
              onTap: () {
                _ctrl.clear();
                widget.onChanged('');
              },
              child: Icon(CupertinoIcons.xmark_circle_fill, size: 15.5, color: t.text3),
            ),
        ],
      ),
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
    final t = GrassBagTokens.of(context);
    if (values.isEmpty) return SizedBox(height: height);
    return SizedBox(
      height: height,
      width: double.infinity,
      child: CustomPaint(
        painter: _SparklinePainter(
          values: values,
          color: color ?? t.primary,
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

class GbMiniChartView extends StatelessWidget {
  const GbMiniChartView({
    super.key,
    required this.data,
    this.kind = 'bar',
    this.title,
    this.height = 170.0,
    this.accent,
  });

  final List<GbChartDatum> data;
  /// `bar` | `line` | `area` | `pie` | `donut`
  final String kind;
  final String? title;
  final double height;
  final Color? accent;

  static const List<Color> _palette = [
    Color(0xFF14B8A6),
    Color(0xFF3B82F6),
    Color(0xFF8B5CF6),
    Color(0xFFF59E0B),
    Color(0xFFEC4899),
    Color(0xFF10B981),
    Color(0xFFEF4444),
  ];

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    if (data.isEmpty) return const SizedBox.shrink();
    final baseColor = accent ?? t.primary;
    final normKind = kind.trim().toLowerCase();

    return GrassBagCard(
      borderRadius: 18,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (title != null && title!.isNotEmpty) ...[
            Text(
              title!,
              style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text),
            ),
            const SizedBox(height: 10),
          ],
          if (normKind == 'pie' || normKind == 'donut')
            Row(
              children: [
                SizedBox(
                  width: math.min(height, 136),
                  height: math.min(height, 136),
                  child: CustomPaint(
                    painter: _PieChartPainter(
                      data: data,
                      palette: _palette,
                      donut: normKind == 'donut',
                      holeColor: t.cardSolid,
                    ),
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < data.length; i++)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 3),
                          child: Row(
                            children: [
                              Container(
                                width: 9,
                                height: 9,
                                decoration: BoxDecoration(
                                  color: data[i].color ?? _palette[i % _palette.length],
                                  shape: BoxShape.circle,
                                ),
                              ),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Text(
                                  data[i].label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 12, color: t.text2),
                                ),
                              ),
                              Text(
                                data[i].value == data[i].value.roundToDouble()
                                    ? '${data[i].value.round()}'
                                    : data[i].value.toStringAsFixed(1),
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                  color: t.text,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            )
          else if (normKind == 'line' || normKind == 'area') ...[
            GbSparklineChart(
              values: [for (final d in data) d.value],
              color: baseColor,
              height: height - 34,
              filled: normKind == 'area',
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
                      style: TextStyle(fontSize: 10.5, color: t.text3),
                    ),
                  ),
              ],
            ),
          ] else
            SizedBox(
              height: height,
              child: LayoutBuilder(
                builder: (_, box) {
                  final maxVal = data.map((d) => d.value.abs()).fold<double>(0.0, math.max);
                  final safeMax = maxVal <= 0 ? 1.0 : maxVal;
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      for (var i = 0; i < data.length; i++)
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                Text(
                                  data[i].value == data[i].value.roundToDouble()
                                      ? '${data[i].value.round()}'
                                      : data[i].value.toStringAsFixed(1),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    fontWeight: FontWeight.w600,
                                    fontFeatures: const [FontFeature.tabularFigures()],
                                    color: t.text2,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Expanded(
                                  child: Align(
                                    alignment: Alignment.bottomCenter,
                                    child: FractionallySizedBox(
                                      heightFactor: (data[i].value.abs() / safeMax).clamp(0.06, 1.0),
                                      widthFactor: 0.72,
                                      child: DecoratedBox(
                                        decoration: BoxDecoration(
                                          color: data[i].color ?? baseColor,
                                          borderRadius: const BorderRadius.vertical(
                                            top: Radius.circular(7),
                                            bottom: Radius.circular(3),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  data[i].label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 10.5, color: t.text3),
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
      ),
    );
  }
}

class _PieChartPainter extends CustomPainter {
  const _PieChartPainter({
    required this.data,
    required this.palette,
    required this.donut,
    required this.holeColor,
  });

  final List<GbChartDatum> data;
  final List<Color> palette;
  final bool donut;
  final Color holeColor;

  @override
  void paint(Canvas canvas, Size size) {
    final total = data.fold<double>(0.0, (sum, d) => sum + d.value.abs());
    if (total <= 0) return;
    final center = Offset(size.width / 2, size.height / 2);
    final radius = math.min(size.width, size.height) / 2 - 2;
    final rect = Rect.fromCircle(center: center, radius: radius);
    var start = -math.pi / 2;
    for (var i = 0; i < data.length; i++) {
      final sweep = (data[i].value.abs() / total) * math.pi * 2;
      final paint = Paint()
        ..color = data[i].color ?? palette[i % palette.length]
        ..style = PaintingStyle.fill;
      canvas.drawArc(rect, start, sweep, true, paint);
      start += sweep;
    }
    if (donut) {
      canvas.drawCircle(center, radius * 0.56, Paint()..color = holeColor);
    }
  }

  @override
  bool shouldRepaint(covariant _PieChartPainter old) =>
      old.data != data || old.donut != donut || old.holeColor != holeColor;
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
    final t = GrassBagTokens.of(context);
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
                          color: entries[i].color ?? (entries[i].completed ? t.ok : t.primary),
                          shape: BoxShape.circle,
                        ),
                      ),
                      if (i + 1 < entries.length)
                        Expanded(
                          child: Container(
                            width: 1.5,
                            margin: const EdgeInsets.symmetric(vertical: 3),
                            color: t.sep,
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
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: t.text,
                                ),
                              ),
                            ),
                            if (entries[i].timestamp != null && entries[i].timestamp!.isNotEmpty)
                              Text(
                                entries[i].timestamp!,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontFeatures: const [FontFeature.tabularFigures()],
                                  color: t.text3,
                                ),
                              ),
                          ],
                        ),
                        if (entries[i].subtitle != null && entries[i].subtitle!.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            entries[i].subtitle!,
                            style: TextStyle(fontSize: 12.2, height: 1.4, color: t.text2),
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
    final t = GrassBagTokens.of(context);
    final bg = color ?? t.primary;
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
              color: bg.withValues(alpha: t.isDark ? 0.28 : 0.16),
              shape: BoxShape.circle,
              border: Border.all(color: bg.withValues(alpha: 0.4), width: 1),
            ),
            clipBehavior: Clip.antiAlias,
            child: (imageUrl != null && imageUrl!.trim().isNotEmpty)
                ? Image.network(
                    imageUrl!.trim(),
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => Center(
                      child: Text(
                        initials,
                        style: TextStyle(
                          fontSize: size * 0.36,
                          fontWeight: FontWeight.w700,
                          color: bg,
                        ),
                      ),
                    ),
                  )
                : Center(
                    child: Text(
                      initials,
                      style: TextStyle(
                        fontSize: size * 0.36,
                        fontWeight: FontWeight.w700,
                        color: bg,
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
                  color: t.ok,
                  shape: BoxShape.circle,
                  border: Border.all(color: t.cardSolid, width: 1.8),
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
  final Color? strokeColor;
  final double strokeWidth;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final fill = fillColor ?? t.primary;
    final norm = kind.trim().toLowerCase();
    final side = strokeWidth > 0
        ? BorderSide(color: strokeColor ?? t.sep, width: strokeWidth)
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
    return Container(
      width: width,
      height: height ?? (width != null && norm == 'circle' ? width : 36),
      decoration: ShapeDecoration(color: fill, shape: shape),
      alignment: Alignment.center,
      child: child,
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
    final t = GrassBagTokens.of(context);
    return Container(
      decoration: BoxDecoration(
        color: t.codeBg,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: t.sep, width: 0.6),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
            color: t.codeBar,
            child: Row(
              children: [
                Text(
                  widget.language.isNotEmpty ? widget.language : 'code',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    fontFamily: 'SF Mono',
                    fontFamilyFallback: const ['Menlo', 'monospace'],
                    color: t.text3,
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
                        color: _copied ? t.ok : t.text2,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        _copied ? '已复制' : '复制',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: _copied ? t.ok : t.text2,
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
                color: t.text,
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
    final t = GrassBagTokens.of(context);
    return GrassBagCard(
      borderRadius: 16,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Row(
        children: [
          GrassBagSquircleIcon(
            icon: _speaking ? CupertinoIcons.stop_fill : CupertinoIcons.speaker_2_fill,
            color: _speaking ? t.err : t.primary,
            size: 34,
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
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text),
                ),
                Text(
                  widget.text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11.5, color: t.text3),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          GrassBagSecondaryGlassButton(
            label: _speaking ? '停止' : '朗读',
            height: 32,
            tier: resolveAmbientGlassTier(context),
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
    final t = GrassBagTokens.of(context);
    final matrix = data.isEmpty ? null : GbQrEncoder.encodeMatrix(data);
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: size,
          height: size,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: backgroundColor,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: t.sep, width: 0.6),
          ),
          child: matrix == null
              ? Center(child: Icon(CupertinoIcons.qrcode, size: size * 0.4, color: t.text3))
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
            style: TextStyle(fontSize: 11.5, color: t.text3),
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
