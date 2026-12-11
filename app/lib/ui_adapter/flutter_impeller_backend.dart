import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/grassbag_glass.dart';
import '../theme/grassbag_theme.dart';
import 'ui_backend.dart';

/// Resolves the active [GbUiRenderBackend] for any widget or Mini-App subtree.
abstract final class GrassBagUiAdapter {
  static GbUiRenderBackend of(BuildContext context) {
    return GrassBagUiAdapterScope.maybeOf(context) ?? FlutterImpellerUiBackend.instance;
  }

  /// Resolves a semantic icon name string (used in Mini-App / SDUI JSON schemas)
  /// to a crisp Cupertino / SF-aligned [IconData].
  static IconData resolveIcon(String? name, {IconData fallback = CupertinoIcons.sparkles}) {
    final key = (name ?? '').trim().toLowerCase();
    return switch (key) {
      'sparkles' || 'ai' => CupertinoIcons.sparkles,
      'bolt' || 'zap' || 'flash' => CupertinoIcons.bolt_fill,
      'clock' || 'timer' || 'schedule' => CupertinoIcons.clock_fill,
      'check' || 'checkmark' || 'todo' || 'tasks' => CupertinoIcons.checkmark_circle_fill,
      'list' || 'checklist' => CupertinoIcons.list_bullet,
      'folder' || 'files' => CupertinoIcons.folder_fill,
      'doc' || 'note' || 'notes' => CupertinoIcons.doc_text_fill,
      'terminal' || 'code' => CupertinoIcons.chevron_left_slash_chevron_right,
      'chart' || 'stats' || 'analytics' => CupertinoIcons.chart_bar_alt_fill,
      'gauge' || 'dashboard' || 'meter' => CupertinoIcons.gauge,
      'desktop' || 'mac' || 'computer' || 'host' => CupertinoIcons.desktopcomputer,
      'globe' || 'web' || 'link' => CupertinoIcons.globe,
      'gear' || 'settings' => CupertinoIcons.gear_solid,
      'search' => CupertinoIcons.search,
      'plus' || 'add' => CupertinoIcons.plus_circle_fill,
      'play' || 'run' => CupertinoIcons.play_fill,
      'pause' => CupertinoIcons.pause_fill,
      'stop' => CupertinoIcons.stop_fill,
      'refresh' || 'sync' => CupertinoIcons.refresh,
      'shield' || 'security' => CupertinoIcons.checkmark_shield_fill,
      'bell' || 'notify' => CupertinoIcons.bell_fill,
      'heart' => CupertinoIcons.heart_fill,
      'star' => CupertinoIcons.star_fill,
      'bookmark' => CupertinoIcons.bookmark_fill,
      'flame' => CupertinoIcons.flame_fill,
      'wrench' || 'tool' || 'tools' => CupertinoIcons.wrench_fill,
      'cube' || 'app' || 'miniapp' => CupertinoIcons.cube_box_fill,
      'grid' || 'apps' => CupertinoIcons.square_grid_2x2_fill,
      'chat' || 'message' => CupertinoIcons.chat_bubble_2_fill,
      'arrow_up_right' || 'send' => CupertinoIcons.paperplane_fill,
      'trash' || 'delete' => CupertinoIcons.trash,
      'copy' => CupertinoIcons.doc_on_doc,
      _ => fallback,
    };
  }
}

/// Primary production [GbUiRenderBackend] rendering 100% pure-Flutter Impeller GPU
/// components across Android, iOS, iPadOS, macOS, and Web — ZERO inline `AppKitView`
/// or `UiKitView` PlatformViews so scrolling, clipping, sheets, and Liquid Glass
/// backdrop sampling stay 100% crisp and glitch-free!
class FlutterImpellerUiBackend extends GbUiRenderBackend {
  const FlutterImpellerUiBackend._();

  static const FlutterImpellerUiBackend instance = FlutterImpellerUiBackend._();

  @override
  String get backendId => 'flutter_impeller_v1';

  @override
  bool get usesInlinePlatformViews => false;

  static Color toneColor(GrassBagTokens t, GbSemanticTone tone) => switch (tone) {
        GbSemanticTone.accent => t.primary,
        GbSemanticTone.ok => t.ok,
        GbSemanticTone.warn => t.warn,
        GbSemanticTone.error => t.err,
        GbSemanticTone.muted => t.text3,
        GbSemanticTone.neutral => t.text,
      };

  @override
  Widget buildSwitch(
    BuildContext context, {
    required bool value,
    required ValueChanged<bool>? onChanged,
    required GrassBagGlassTier tier,
    Color? activeColor,
  }) {
    final t = GrassBagTokens.of(context);
    final resolvedActive = activeColor ??
        (t.isDark ? const Color(0xFF30D158) : const Color(0xFF34C759));
    final resolvedInactive =
        t.isDark ? const Color(0x4DEBEBF5) : const Color(0x363C3C43);
    return GbAppleHigSwitch(
      value: value,
      onChanged: onChanged,
      activeColor: resolvedActive,
      inactiveColor: resolvedInactive,
      compactDesktop: GrassBagAppleNativeUi.isMacOs,
    );
  }

  @override
  Widget buildSlider(
    BuildContext context, {
    required double value,
    required double min,
    required double max,
    required ValueChanged<double>? onChanged,
    ValueChanged<double>? onChangeEnd,
    int? divisions,
    Color? activeColor,
    required GrassBagGlassTier tier,
  }) {
    final t = GrassBagTokens.of(context);
    final rawActive = activeColor ?? t.primary;
    final resolvedActive = (t.isDark && rawActive.computeLuminance() > 0.65)
        ? Color.lerp(rawActive, t.cardSolid, 0.30)!
        : rawActive;
    final resolvedInactive =
        t.isDark ? const Color(0x38FFFFFF) : const Color(0x200F172A);
    return GbAppleHigSlider(
      value: value,
      min: min,
      max: max,
      divisions: divisions,
      activeColor: resolvedActive,
      inactiveColor: resolvedInactive,
      onChanged: onChanged,
      onChangeEnd: onChangeEnd,
      compactDesktop: GrassBagAppleNativeUi.isMacOs,
    );
  }

  @override
  Widget buildSegmentedControl(
    BuildContext context, {
    required List<String> labels,
    required int selectedIndex,
    required ValueChanged<int> onSelected,
    required GrassBagGlassTier tier,
    double height = 38.0,
  }) {
    return GbAppleHigSegmentedControl(
      labels: labels,
      selectedIndex: selectedIndex,
      onSelected: onSelected,
      height: height,
      compactDesktop: GrassBagAppleNativeUi.isMacOs,
    );
  }

  @override
  Widget buildButton(
    BuildContext context, {
    required String label,
    required VoidCallback? onTap,
    required GrassBagGlassTier tier,
    GbButtonVariant variant = GbButtonVariant.secondary,
    IconData? icon,
    double height = 40.0,
    bool loading = false,
    bool expanded = false,
    bool insideGlass = true,
  }) {
    final effectiveTap = loading ? null : onTap;
    final Widget btn = switch (variant) {
      GbButtonVariant.primary => GrassBagPrimaryGlassButton(
          label: loading ? '$label…' : label,
          icon: icon,
          height: height,
          tier: tier,
          insideGlass: insideGlass,
          enabled: effectiveTap != null,
          onTap: effectiveTap,
        ),
      GbButtonVariant.danger => GrassBagSecondaryGlassButton(
          label: loading ? '$label…' : label,
          icon: icon,
          height: height,
          tier: tier,
          insideGlass: insideGlass,
          destructive: true,
          enabled: effectiveTap != null,
          onTap: effectiveTap,
        ),
      GbButtonVariant.ghost => GrassBagSecondaryGlassButton(
          label: loading ? '$label…' : label,
          icon: icon,
          height: height,
          tier: tier,
          insideGlass: true,
          accentForeground: true,
          enabled: effectiveTap != null,
          onTap: effectiveTap,
        ),
      GbButtonVariant.secondary => GrassBagSecondaryGlassButton(
          label: loading ? '$label…' : label,
          icon: icon,
          height: height,
          tier: tier,
          insideGlass: insideGlass,
          enabled: effectiveTap != null,
          onTap: effectiveTap,
        ),
    };
    if (!expanded) return btn;
    return SizedBox(width: double.infinity, child: btn);
  }

  @override
  Widget buildTextField(
    BuildContext context, {
    required TextEditingController controller,
    String? placeholder,
    String? label,
    int maxLines = 1,
    bool obscureText = false,
    ValueChanged<String>? onChanged,
    ValueChanged<String>? onSubmitted,
  }) {
    final t = GrassBagTokens.of(context);
    final field = GrassBagTextField(
      controller: controller,
      placeholder: placeholder,
      maxLines: maxLines,
      obscureText: obscureText,
      onChanged: onChanged,
      onSubmitted: onSubmitted,
      insideGlass: true,
    );
    if (label == null || label.trim().isEmpty) return field;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 6),
          child: Text(
            label.trim(),
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: t.text2,
            ),
          ),
        ),
        field,
      ],
    );
  }

  @override
  Widget buildChipGroup(
    BuildContext context, {
    required List<String> options,
    required String selected,
    required ValueChanged<String> onSelected,
  }) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final opt in options)
          GrassBagFilterChip(
            label: opt,
            selected: opt == selected,
            onTap: () => onSelected(opt),
          ),
      ],
    );
  }

  @override
  Widget buildCard(
    BuildContext context, {
    required Widget child,
    double borderRadius = 20.0,
    EdgeInsetsGeometry padding = const EdgeInsets.all(14),
    bool elevated = false,
  }) {
    return GrassBagCard(
      borderRadius: borderRadius,
      padding: padding,
      elevated: elevated,
      child: child,
    );
  }

  @override
  Widget buildBadge(
    BuildContext context, {
    required String label,
    GbSemanticTone tone = GbSemanticTone.neutral,
  }) {
    final t = GrassBagTokens.of(context);
    final color = toneColor(t, tone);
    return Align(
      alignment: Alignment.centerLeft,
      child: GrassBagFresnelGlassSurface(
        isPill: true,
        innerWell: true,
        tintColor: color.withValues(alpha: t.isDark ? 0.22 : 0.12),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: color),
        ),
      ),
    );
  }

  @override
  Widget buildProgress(
    BuildContext context, {
    required double ratio,
    String? label,
    GbSemanticTone tone = GbSemanticTone.accent,
  }) {
    final t = GrassBagTokens.of(context);
    final clamped = ratio.isFinite ? ratio.clamp(0.0, 1.0).toDouble() : 0.0;
    final barColor = tone == GbSemanticTone.neutral ? t.primary : toneColor(t, tone);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (label != null && label.isNotEmpty) ...[
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, color: t.text2),
                ),
              ),
              const SizedBox(width: 8),
              Text(
                '${(clamped * 100).round()}%',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: barColor,
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
        ],
        GrassBagProgressBar(
          value: clamped,
          height: 6.5,
          trackColor: t.fill1,
          color: barColor,
        ),
      ],
    );
  }

  @override
  Widget buildAlert(
    BuildContext context, {
    String? title,
    required String message,
    GbSemanticTone tone = GbSemanticTone.warn,
  }) {
    final bannerTone = switch (tone) {
      GbSemanticTone.ok => GrassBagBannerTone.ok,
      GbSemanticTone.error => GrassBagBannerTone.error,
      GbSemanticTone.accent || GbSemanticTone.neutral || GbSemanticTone.muted =>
        GrassBagBannerTone.info,
      GbSemanticTone.warn => GrassBagBannerTone.warn,
    };
    final icon = switch (tone) {
      GbSemanticTone.ok => CupertinoIcons.checkmark_circle_fill,
      GbSemanticTone.error => CupertinoIcons.exclamationmark_triangle_fill,
      GbSemanticTone.accent || GbSemanticTone.neutral || GbSemanticTone.muted =>
        CupertinoIcons.info_circle_fill,
      GbSemanticTone.warn => CupertinoIcons.exclamationmark_circle_fill,
    };
    return GrassBagStatusBanner(
      tone: bannerTone,
      icon: icon,
      title: (title != null && title.isNotEmpty) ? title : null,
      message: message,
      borderRadius: 16,
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
    );
  }

  @override
  Widget buildMetric(
    BuildContext context, {
    required String label,
    required String value,
    String? delta,
    GbSemanticTone tone = GbSemanticTone.neutral,
  }) {
    final t = GrassBagTokens.of(context);
    final color = toneColor(t, tone);
    return GrassBagCard(
      borderRadius: 18,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11.5, color: t.text3),
          ),
          const SizedBox(height: 5),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.3,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: color,
            ),
          ),
          if (delta != null && delta.isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(
              delta,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: color),
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget buildListTile(
    BuildContext context, {
    Widget? leading,
    required String title,
    String? subtitle,
    Widget? trailing,
    bool showChevron = false,
    VoidCallback? onTap,
  }) {
    return GrassBagListTile(
      leading: leading,
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: (subtitle != null && subtitle.isNotEmpty)
          ? Text(subtitle, maxLines: 2, overflow: TextOverflow.ellipsis)
          : null,
      trailing: trailing,
      showChevron: showChevron,
      onTap: onTap,
    );
  }

  @override
  Widget buildEmptyState(
    BuildContext context, {
    required IconData icon,
    required String title,
    String? subtitle,
    String? actionLabel,
    VoidCallback? onAction,
    required GrassBagGlassTier tier,
  }) {
    return GrassBagEmptyStateCard(
      icon: icon,
      title: title,
      subtitle: subtitle,
      actionLabel: actionLabel,
      onAction: onAction,
      tier: tier,
    );
  }
}

// ---------------------------------------------------------------------------
// Pure-Flutter Impeller Apple HIG Controls (ZERO PlatformView bugs!)
// ---------------------------------------------------------------------------

/// Crisp, scroll-safe, clip-safe Apple HIG capsule toggle switch rendered purely on
/// Flutter Impeller (macOS `42×24`, iOS/iPadOS `52×30`) with spring thumb physics,
/// press elongation, hover pointer feedback, and zero `AppKitView` / `UiKitView` glitches.
class GbAppleHigSwitch extends StatefulWidget {
  const GbAppleHigSwitch({
    super.key,
    required this.value,
    required this.onChanged,
    required this.activeColor,
    required this.inactiveColor,
    this.compactDesktop = false,
  });

  final bool value;
  final ValueChanged<bool>? onChanged;
  final Color activeColor;
  final Color inactiveColor;
  final bool compactDesktop;

  @override
  State<GbAppleHigSwitch> createState() => _GbAppleHigSwitchState();
}

class _GbAppleHigSwitchState extends State<GbAppleHigSwitch> {
  bool _pressed = false;
  bool _hovered = false;
  double _dragDx = 0.0;

  void _toggle() {
    final cb = widget.onChanged;
    if (cb == null) return;
    HapticFeedback.lightImpact();
    cb(!widget.value);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onChanged != null;
    final trackW = widget.compactDesktop ? 42.0 : 52.0;
    final trackH = widget.compactDesktop ? 24.0 : 30.0;
    final pad = 2.0;
    final baseThumbH = trackH - pad * 2;
    final thumbW = _pressed ? baseThumbH + (widget.compactDesktop ? 4.0 : 6.0) : baseThumbH;
    final bg = Color.lerp(
      widget.value ? widget.activeColor : widget.inactiveColor,
      Colors.white,
      _hovered && enabled ? 0.06 : 0.0,
    )!;
    final effectiveBg = enabled ? bg : bg.withValues(alpha: bg.a * 0.48);

    return Semantics(
      toggled: widget.value,
      enabled: enabled,
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
          onTapUp: enabled
              ? (_) {
                  setState(() => _pressed = false);
                  _toggle();
                }
              : null,
          onTapCancel: () => setState(() => _pressed = false),
          onHorizontalDragStart: enabled
              ? (_) {
                  _dragDx = 0.0;
                  setState(() => _pressed = true);
                }
              : null,
          onHorizontalDragUpdate: enabled
              ? (d) {
                  _dragDx += d.delta.dx;
                }
              : null,
          onHorizontalDragEnd: enabled
              ? (d) {
                  setState(() => _pressed = false);
                  final vx = d.primaryVelocity ?? 0.0;
                  bool? next;
                  if (_dragDx >= 10.0 || vx > 240.0) {
                    next = true;
                  } else if (_dragDx <= -10.0 || vx < -240.0) {
                    next = false;
                  }
                  _dragDx = 0.0;
                  if (next != null && next != widget.value) {
                    HapticFeedback.lightImpact();
                    widget.onChanged?.call(next);
                  }
                }
              : null,
          onHorizontalDragCancel: () {
            _dragDx = 0.0;
            if (mounted) setState(() => _pressed = false);
          },
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 2),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 190),
              curve: Curves.easeOutCubic,
              width: trackW,
              height: trackH,
              padding: EdgeInsets.all(pad),
              decoration: ShapeDecoration(
                color: effectiveBg,
                shape: const StadiumBorder(),
              ),
              child: AnimatedAlign(
                duration: const Duration(milliseconds: 210),
                curve: Curves.easeOutBack,
                alignment: widget.value ? Alignment.centerRight : Alignment.centerLeft,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 130),
                  curve: Curves.easeOutCubic,
                  width: thumbW,
                  height: baseThumbH,
                  decoration: ShapeDecoration(
                    color: enabled ? Colors.white : Colors.white.withValues(alpha: 0.78),
                    shape: const StadiumBorder(),
                    shadows: const [
                      BoxShadow(
                        color: Color(0x28000000),
                        blurRadius: 5,
                        offset: Offset(0, 1.5),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Crisp, scroll-safe pure-Flutter Apple HIG slider replacing embedded `NSSlider` / `UISlider`.
class GbAppleHigSlider extends StatefulWidget {
  const GbAppleHigSlider({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.activeColor,
    required this.inactiveColor,
    required this.onChanged,
    this.onChangeEnd,
    this.divisions,
    this.compactDesktop = false,
  });

  final double value;
  final double min;
  final double max;
  final Color activeColor;
  final Color inactiveColor;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double>? onChangeEnd;
  final int? divisions;
  final bool compactDesktop;

  @override
  State<GbAppleHigSlider> createState() => _GbAppleHigSliderState();
}

class _GbAppleHigSliderState extends State<GbAppleHigSlider> {
  bool _dragging = false;
  bool _hovered = false;
  int? _lastStep;

  double get _safeMax => widget.max > widget.min ? widget.max : widget.min + 1.0;

  double _resolveFromDx(double dx, double width, bool isRtl) {
    final thumbR = widget.compactDesktop ? 9.5 : 12.0;
    final usable = math.max(1.0, width - thumbR * 2);
    final raw = ((dx - thumbR) / usable).clamp(0.0, 1.0);
    final norm = isRtl ? 1.0 - raw : raw;
    var next = widget.min + norm * (_safeMax - widget.min);
    final div = widget.divisions;
    if (div != null && div > 0) {
      final step = (_safeMax - widget.min) / div;
      final stepIdx = ((next - widget.min) / step).round().clamp(0, div);
      if (_lastStep != null && _lastStep != stepIdx) {
        HapticFeedback.selectionClick();
      }
      _lastStep = stepIdx;
      next = widget.min + stepIdx * step;
    }
    return next.clamp(widget.min, _safeMax);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onChanged != null;
    final t = GrassBagTokens.of(context);
    final norm = ((widget.value.clamp(widget.min, _safeMax) - widget.min) /
            (_safeMax - widget.min))
        .clamp(0.0, 1.0);
    final height = widget.compactDesktop ? 32.0 : 38.0;
    final trackH = widget.compactDesktop ? 4.5 : 5.5;
    final thumbD = widget.compactDesktop
        ? (_dragging ? 20.0 : (_hovered ? 18.5 : 17.5))
        : (_dragging ? 26.0 : 23.0);
    final thumbR = widget.compactDesktop ? 9.5 : 12.0;

    return Semantics(
      slider: true,
      enabled: enabled,
      value: '${(norm * 100).round()}%',
      child: SizedBox(
        height: height,
        child: LayoutBuilder(
          builder: (ctx, box) {
            final width = box.maxWidth.isFinite ? box.maxWidth : 220.0;
            final isRtl = Directionality.of(ctx) == TextDirection.rtl;
            final usable = math.max(1.0, width - thumbR * 2);
            final thumbCenterX = thumbR + (isRtl ? (1.0 - norm) : norm) * usable;
            final activeW = math.max(0.0, thumbCenterX);

            return MouseRegion(
              cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
              onEnter: (_) => setState(() => _hovered = true),
              onExit: (_) => setState(() => _hovered = false),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: enabled
                    ? (d) {
                        final v = _resolveFromDx(d.localPosition.dx, width, isRtl);
                        HapticFeedback.selectionClick();
                        widget.onChanged?.call(v);
                        widget.onChangeEnd?.call(v);
                      }
                    : null,
                onHorizontalDragStart: enabled
                    ? (d) {
                        setState(() => _dragging = true);
                        final v = _resolveFromDx(d.localPosition.dx, width, isRtl);
                        widget.onChanged?.call(v);
                      }
                    : null,
                onHorizontalDragUpdate: enabled
                    ? (d) {
                        final v = _resolveFromDx(d.localPosition.dx, width, isRtl);
                        widget.onChanged?.call(v);
                      }
                    : null,
                onHorizontalDragEnd: enabled
                    ? (_) {
                        setState(() => _dragging = false);
                        _lastStep = null;
                        widget.onChangeEnd?.call(widget.value.clamp(widget.min, _safeMax));
                      }
                    : null,
                onHorizontalDragCancel: () {
                  _lastStep = null;
                  if (mounted) setState(() => _dragging = false);
                },
                child: () {
                  final trackStack = Stack(
                    alignment: Alignment.centerLeft,
                    clipBehavior: Clip.none,
                    children: [
                      // Inactive background track
                      Positioned(
                        left: thumbR * 0.4,
                        right: thumbR * 0.4,
                        child: Container(
                          height: trackH,
                          decoration: ShapeDecoration(
                            color: widget.inactiveColor,
                            shape: const StadiumBorder(),
                          ),
                        ),
                      ),
                      // Active filled track
                      Positioned(
                        left: isRtl ? null : thumbR * 0.4,
                        right: isRtl ? thumbR * 0.4 : null,
                        width: math.max(trackH, (isRtl ? (width - activeW) : activeW) - thumbR * 0.4),
                        child: Container(
                          height: trackH,
                          decoration: ShapeDecoration(
                            color: widget.activeColor,
                            shape: const StadiumBorder(),
                          ),
                        ),
                      ),
                      // Optional discrete tick markers
                      if (widget.divisions != null &&
                          widget.divisions! > 1 &&
                          widget.divisions! <= 12)
                        for (var i = 1; i < widget.divisions!; i++)
                          Positioned(
                            left: thumbR + (i / widget.divisions!) * usable - 1.5,
                            child: Container(
                              width: 3,
                              height: 3,
                              decoration: BoxDecoration(
                                color: t.isDark
                                    ? Colors.white.withValues(alpha: 0.24)
                                    : Colors.black.withValues(alpha: 0.16),
                                shape: BoxShape.circle,
                              ),
                            ),
                          ),
                      // Tactile circular thumb
                      Positioned(
                        left: thumbCenterX - thumbD * 0.5,
                        child: AnimatedContainer(
                          duration: const Duration(milliseconds: 120),
                          curve: Curves.easeOutCubic,
                          width: thumbD,
                          height: thumbD,
                          decoration: ShapeDecoration(
                            color: Colors.white,
                            shape: CircleBorder(
                              side: BorderSide(
                                color: t.isDark
                                    ? Colors.white.withValues(alpha: 0.18)
                                    : Colors.black.withValues(alpha: 0.08),
                                width: 0.5,
                              ),
                            ),
                            shadows: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: _dragging ? 0.28 : 0.18),
                                blurRadius: _dragging ? 8 : 5,
                                offset: const Offset(0, 1.5),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  );
                  return enabled
                      ? trackStack
                      : Opacity(opacity: 0.45, child: trackStack);
                }(),
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Anti-squish pure-Flutter Apple HIG Segmented Control:
/// - Smoothly animates a floating pill thumb across segments when all labels fit comfortably.
/// - Automatically switches to a horizontal scrollable pill strip whenever the container
///   is too narrow for all labels (preventing squished / clipped Chinese labels on macOS & iOS!).
class GbAppleHigSegmentedControl extends StatelessWidget {
  const GbAppleHigSegmentedControl({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
    this.height = 38.0,
    this.compactDesktop = false,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final double height;
  final bool compactDesktop;

  @override
  Widget build(BuildContext context) {
    if (labels.isEmpty) return const SizedBox.shrink();
    final t = GrassBagTokens.of(context);
    final safeIdx = selectedIndex.clamp(0, labels.length - 1);
    final resolvedH = compactDesktop ? height.clamp(30.0, 38.0) : height.clamp(34.0, 44.0);
    final bg = t.isDark ? const Color(0x30787880) : const Color(0x16767680);
    final thumbBg = t.isDark ? const Color(0xFF343E4E) : Colors.white;
    final fontSize = resolvedH <= 34 ? 12.2 : 13.0;
    final selectedStyle = TextStyle(
      fontSize: fontSize,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.15,
      fontFeatures: const [FontFeature.tabularFigures()],
      color: t.isDark ? Colors.white : t.text,
    );
    final unselectedStyle = TextStyle(
      fontSize: fontSize,
      fontWeight: FontWeight.w500,
      letterSpacing: -0.1,
      fontFeatures: const [FontFeature.tabularFigures()],
      color: t.text2,
    );

    return LayoutBuilder(
      builder: (ctx, box) {
        final maxW = box.maxWidth.isFinite ? box.maxWidth : 360.0;
        // Estimate minimum comfortable width per label so multi-character Chinese tabs never crush!
        double longestLabelEst = 0.0;
        for (final lbl in labels) {
          var units = 0.0;
          for (final cu in lbl.codeUnits) {
            units += cu > 0xFF ? 1.0 : 0.56;
          }
          final w = units * fontSize + 22.0;
          if (w > longestLabelEst) longestLabelEst = w;
        }
        final equalSlotW = (maxW - 6.0) / labels.length;
        final needsScroll = labels.length >= 6 || equalSlotW < math.max(54.0, longestLabelEst);

        if (needsScroll) {
          return Container(
            height: resolvedH,
            decoration: ShapeDecoration(
              color: bg,
              shape: const StadiumBorder(),
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                physics: const BouncingScrollPhysics(),
                padding: const EdgeInsets.all(2.5),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < labels.length; i++)
                      MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            if (i != safeIdx) {
                              HapticFeedback.selectionClick();
                              onSelected(i);
                            }
                          },
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 180),
                            curve: Curves.easeOutCubic,
                            alignment: Alignment.center,
                            padding: const EdgeInsets.symmetric(horizontal: 13),
                            decoration: ShapeDecoration(
                              color: i == safeIdx ? thumbBg : Colors.transparent,
                              shape: const StadiumBorder(),
                              shadows: (i == safeIdx && !t.isDark)
                                  ? const [
                                      BoxShadow(
                                        color: Color(0x16000000),
                                        blurRadius: 5,
                                        offset: Offset(0, 1.5),
                                      ),
                                    ]
                                  : null,
                            ),
                            child: Text(
                              labels[i],
                              maxLines: 1,
                              softWrap: false,
                              style: i == safeIdx ? selectedStyle : unselectedStyle,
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

        final alignX = labels.length <= 1
            ? 0.0
            : (-1.0 + (2.0 * safeIdx) / (labels.length - 1));
        return Container(
          height: resolvedH,
          padding: const EdgeInsets.all(2.5),
          decoration: ShapeDecoration(
            color: bg,
            shape: const StadiumBorder(),
          ),
          child: Stack(
            children: [
              // Sliding active pill thumb
              AnimatedAlign(
                duration: const Duration(milliseconds: 210),
                curve: Curves.easeOutCubic,
                alignment: Alignment(alignX, 0.0),
                child: FractionallySizedBox(
                  widthFactor: 1.0 / labels.length,
                  heightFactor: 1.0,
                  child: DecoratedBox(
                    decoration: ShapeDecoration(
                      color: thumbBg,
                      shape: const StadiumBorder(),
                      shadows: t.isDark
                          ? const [
                              BoxShadow(
                                color: Color(0x2A000000),
                                blurRadius: 4,
                                offset: Offset(0, 1),
                              ),
                            ]
                          : const [
                              BoxShadow(
                                color: Color(0x18000000),
                                blurRadius: 6,
                                offset: Offset(0, 1.5),
                              ),
                            ],
                    ),
                  ),
                ),
              ),
              // Foreground interactive segment labels
              Row(
                children: [
                  for (var i = 0; i < labels.length; i++)
                    Expanded(
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            if (i != safeIdx) {
                              HapticFeedback.selectionClick();
                              onSelected(i);
                            }
                          },
                          child: Center(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 6),
                              child: Text(
                                labels[i],
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.center,
                                style: i == safeIdx ? selectedStyle : unselectedStyle,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ],
          ),
        );
      },
    );
  }
}
