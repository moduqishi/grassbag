import 'package:flutter/widgets.dart';

import '../theme/grassbag_theme.dart';
import 'gb_rich_components.dart';

/// Semantic button visual variant mapped cleanly by every [GbUiRenderBackend].
enum GbButtonVariant {
  primary,
  secondary,
  danger,
  ghost,
}

/// Semantic tone for alerts, badges, and metrics.
enum GbSemanticTone {
  neutral,
  accent,
  ok,
  warn,
  error,
  muted,
}

/// Decoupled Render Backend interface for the GrassBag UI Adapter Layer.
///
/// Every core control and declarative Mini-App / SDUI primitive renders through this
/// contract. Today [FlutterImpellerUiBackend] powers Android, iOS, iPadOS, macOS, and
/// Web with zero broken inline PlatformViews; in the future, a pure SwiftUI / AppKit /
/// UIKit backend can implement the exact same contract without changing business screens
/// or Mini-App schemas.
abstract class GbUiRenderBackend {
  const GbUiRenderBackend();

  String get backendId;

  /// False when controls are rendered cleanly on the GPU compositor without
  /// embedding `AppKitView` / `UiKitView` PlatformViews inside scrollables or glass layers.
  bool get usesInlinePlatformViews => false;

  Widget buildSwitch(
    BuildContext context, {
    required bool value,
    required ValueChanged<bool>? onChanged,
    required GrassBagGlassTier tier,
    Color? activeColor,
  });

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
  });

  Widget buildSegmentedControl(
    BuildContext context, {
    required List<String> labels,
    required int selectedIndex,
    required ValueChanged<int> onSelected,
    required GrassBagGlassTier tier,
    double height = 38.0,
  });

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
  });

  Widget buildTextField(
    BuildContext context, {
    required TextEditingController controller,
    String? placeholder,
    String? label,
    int maxLines = 1,
    bool obscureText = false,
    ValueChanged<String>? onChanged,
    ValueChanged<String>? onSubmitted,
  });

  Widget buildChipGroup(
    BuildContext context, {
    required List<String> options,
    required String selected,
    required ValueChanged<String> onSelected,
  });

  Widget buildCard(
    BuildContext context, {
    required Widget child,
    double borderRadius = 20.0,
    EdgeInsetsGeometry padding = const EdgeInsets.all(14),
    bool elevated = false,
  });

  Widget buildBadge(
    BuildContext context, {
    required String label,
    GbSemanticTone tone = GbSemanticTone.neutral,
  });

  Widget buildProgress(
    BuildContext context, {
    required double ratio,
    String? label,
    GbSemanticTone tone = GbSemanticTone.accent,
  });

  Widget buildAlert(
    BuildContext context, {
    String? title,
    required String message,
    GbSemanticTone tone = GbSemanticTone.warn,
  });

  Widget buildMetric(
    BuildContext context, {
    required String label,
    required String value,
    String? delta,
    GbSemanticTone tone = GbSemanticTone.neutral,
  });

  Widget buildListTile(
    BuildContext context, {
    Widget? leading,
    required String title,
    String? subtitle,
    Widget? trailing,
    bool showChevron = false,
    VoidCallback? onTap,
  });

  Widget buildEmptyState(
    BuildContext context, {
    required IconData icon,
    required String title,
    String? subtitle,
    String? actionLabel,
    VoidCallback? onAction,
    required GrassBagGlassTier tier,
  });

  Widget buildStepper(
    BuildContext context, {
    required num value,
    num min = 0,
    num max = 100,
    num step = 1,
    String? label,
    String unit = '',
    required ValueChanged<num>? onChanged,
  });

  Widget buildGauge(
    BuildContext context, {
    required double value,
    double min = 0.0,
    double max = 100.0,
    String? label,
    String? currentValueLabel,
    String? minLabel,
    String? maxLabel,
    Color? color,
    double size = 76.0,
    bool linear = false,
  });

  Widget buildPicker(
    BuildContext context, {
    String? title,
    required List<GbPickerOption> options,
    required String selectedValue,
    required ValueChanged<String>? onChanged,
    String style = 'menu',
    required GrassBagGlassTier tier,
  });

  Widget buildDatePicker(
    BuildContext context, {
    String? title,
    required DateTime value,
    required ValueChanged<DateTime>? onChanged,
    String mode = 'date',
    required GrassBagGlassTier tier,
  });

  Widget buildColorPicker(
    BuildContext context, {
    String? title,
    required String hexColor,
    required ValueChanged<String>? onChanged,
  });

  Widget buildDisclosure(
    BuildContext context, {
    required String title,
    String? subtitle,
    IconData? icon,
    bool initiallyExpanded = false,
    required Widget child,
  });

  Widget buildSearchBar(
    BuildContext context, {
    required String value,
    String placeholder = '搜索…',
    required ValueChanged<String> onChanged,
    ValueChanged<String>? onSubmitted,
  });

  Widget buildSparkline(
    BuildContext context, {
    required List<double> values,
    Color? color,
    double height = 48.0,
    bool filled = true,
  });

  Widget buildChart(
    BuildContext context, {
    required List<GbChartDatum> data,
    String kind = 'bar',
    String? title,
    double height = 170.0,
    Color? accent,
    double? ruleValue,
    String? ruleLabel,
  });

  Widget buildTimeline(
    BuildContext context, {
    required List<GbTimelineEntry> entries,
  });

  Widget buildAvatar(
    BuildContext context, {
    String label = 'GB',
    String? imageUrl,
    double size = 40.0,
    Color? color,
    bool online = false,
  });

  Widget buildQrCode(
    BuildContext context, {
    required String data,
    double size = 168.0,
    Color? foregroundColor,
    Color? backgroundColor,
    String? caption,
  });

  Widget buildCodeBlock(
    BuildContext context, {
    required String code,
    String language = '',
    VoidCallback? onCopied,
  });

  Widget buildShape(
    BuildContext context, {
    required String kind,
    double? width,
    double? height,
    double cornerRadius = 12.0,
    Color? fillColor,
    Color? strokeColor,
    double strokeWidth = 0.0,
    Widget? child,
  });

  Widget buildTtsBar(
    BuildContext context, {
    required String text,
    String title = '语音朗读',
  });

  Widget buildWebView(
    BuildContext context, {
    required String htmlOrUrl,
    double height = 280.0,
    bool isUrl = false,
  });

  Widget buildMermaid(
    BuildContext context, {
    required String source,
    double height = 240.0,
  });

  Widget buildSvg(
    BuildContext context, {
    required String svgMarkup,
    double height = 180.0,
  });

  Widget buildCanvas(
    BuildContext context, {
    required List<Map<String, dynamic>> commands,
    double? width,
    double height = 180.0,
    Color? backgroundColor,
    double cornerRadius = 16.0,
  });

  Widget buildDataTable(
    BuildContext context, {
    required List<GbTableColumn> columns,
    required List<Map<String, Object?>> rows,
    bool sortable = true,
    bool striped = true,
    String emptyText = '暂无数据',
    void Function(Map<String, Object?> row, int index)? onRowTap,
  });

  Widget buildLiveActivity(
    BuildContext context, {
    required String title,
    String? subtitle,
    String? leadingText,
    String? trailingText,
    String? badge,
    double? progress,
    Color? accent,
    IconData icon = const IconData(0),
    bool compact = false,
  });

  Widget buildGradient(
    BuildContext context, {
    required List<Color> colors,
    String kind = 'linear',
    AlignmentGeometry begin = Alignment.topLeft,
    AlignmentGeometry end = Alignment.bottomRight,
    double? width,
    double? height,
    double cornerRadius = 14.0,
    Widget? child,
  });

  Widget buildTimerText(
    BuildContext context, {
    required DateTime targetDate,
    String mode = 'countdown',
    TextStyle? style,
    VoidCallback? onComplete,
  });

  Widget buildRatingStars(
    BuildContext context, {
    required int value,
    int max = 5,
    double size = 24.0,
    Color? color,
    ValueChanged<int>? onChanged,
  });
}

/// Global coordinator & InheritedWidget scope providing the active [GbUiRenderBackend].
class GrassBagUiAdapterScope extends InheritedWidget {
  const GrassBagUiAdapterScope({
    super.key,
    required this.backend,
    required super.child,
  });

  final GbUiRenderBackend backend;

  static GbUiRenderBackend? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<GrassBagUiAdapterScope>()?.backend;
  }

  @override
  bool updateShouldNotify(GrassBagUiAdapterScope oldWidget) =>
      oldWidget.backend != backend;
}
