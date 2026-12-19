import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/native_bridge.dart';
import '../theme/grassbag_glass.dart';
import '../theme/grassbag_ios27_primitives.dart';
import '../theme/grassbag_theme.dart';
import '../ui/common/grassbag_sheets.dart';
import '../ui/sdui/sdui_renderer.dart';
import 'flutter_impeller_backend.dart';
import 'gb_rich_components.dart';
import 'mini_app_floating_capsule.dart';
import 'mini_app_io.dart';
import 'mini_app_permissions.dart';
import 'mini_app_theme.dart';
import 'scripting_modern_components.dart';
import 'scripting_navigation_shell.dart';
import 'scripting_runtime.dart';
import 'scripting_style_modifier.dart';
import 'scripting_webview_bridge.dart';
import 'ui_backend.dart';

/// SwiftUI `ListStyle` variants propagated down the Scripting widget tree.
enum ScriptingListStyle {
  insetGrouped,
  grouped,
  plain,
  inset,
  sidebar;

  static ScriptingListStyle parse(Object? raw) {
    final key = raw
            ?.toString()
            .trim()
            .toLowerCase()
            .replaceAll('_', '')
            .replaceAll('-', '') ??
        '';
    return switch (key) {
      'plain' => ScriptingListStyle.plain,
      'grouped' => ScriptingListStyle.grouped,
      'inset' => ScriptingListStyle.inset,
      'sidebar' => ScriptingListStyle.sidebar,
      _ => ScriptingListStyle.insetGrouped,
    };
  }
}

/// Propagates the enclosing SwiftUI `List`/`Form` style and list membership
/// down to descendant `Section`, `Button`, and row widgets.
class ScriptingListStyleScope extends InheritedWidget {
  const ScriptingListStyleScope({
    super.key,
    required this.style,
    this.insideList = true,
    required super.child,
  });

  final ScriptingListStyle style;
  final bool insideList;

  static ScriptingListStyleScope? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<ScriptingListStyleScope>();
  }

  static ScriptingListStyle styleOf(BuildContext context) {
    return maybeOf(context)?.style ?? ScriptingListStyle.insetGrouped;
  }

  static bool isInsideList(BuildContext context) {
    return maybeOf(context)?.insideList == true;
  }

  @override
  bool updateShouldNotify(covariant ScriptingListStyleScope oldWidget) =>
      oldWidget.style != style || oldWidget.insideList != insideList;
}

/// Renders a resolved [ScriptingVNode] tree produced by [ScriptingEngine] into native
/// GrassBag UI Adapter / Impeller Liquid Glass widgets.
///
/// Supports 60+ SwiftUI / iOS Scripting tags + GrassBag flagship extended components +
/// SwiftUI-style view modifiers (`padding`, `frame`, `background`, `foregroundStyle`,
/// `cornerRadius`, `clipShape`, `border`, `opacity`, `shadow`, `font`, `onTapGesture`,
/// `sheet`, `navigationTitle`, `toolbar`, `searchable`).
class ScriptingVNodeRenderer extends StatefulWidget {
  const ScriptingVNodeRenderer({
    super.key,
    required this.node,
    required this.engine,
    required this.tier,
    this.onNavigationTitle,
    this.onCopied,
  });

  final ScriptingVNode node;
  final ScriptingEngine engine;
  final GrassBagGlassTier tier;
  final ValueChanged<String>? onNavigationTitle;
  final ValueChanged<String>? onCopied;

  /// Inspects a resolved VNode tree (top 3 levels) for `preferredColorScheme` (`"dark"` | `"light"`).
  static Brightness? findPreferredBrightness(ScriptingVNode? root, {int maxDepth = 4}) {
    if (root == null || maxDepth < 0) return null;
    final raw = root.props['preferredColorScheme']?.toString().trim().toLowerCase();
    if (raw == 'dark') return Brightness.dark;
    if (raw == 'light') return Brightness.light;
    if (maxDepth == 0) return null;
    for (final c in root.children) {
      if (c is ScriptingVNode) {
        final found = findPreferredBrightness(c, maxDepth: maxDepth - 1);
        if (found != null) return found;
      }
    }
    return null;
  }

  /// Returns true when the root VNode owns full-bleed scrolling / tab / navigation chrome
  /// and should receive a bounded full-screen viewport rather than an outer SingleChildScrollView.
  static bool prefersFullBleedViewport(ScriptingVNode? root) {
    if (root == null) return false;
    const fullScreenTags = <String>{
      'TabView',
      'Navigation',
      'NavigationStack',
      'NavigationView',
      'NavigationSplitView',
      'ZStack',
      'ScrollView',
      'List',
      'Form',
      'WebView',
      'Map',
    };
    if (fullScreenTags.contains(root.tag)) return true;
    if ((root.isFragment || root.tag == 'ThemeProvider') &&
        root.children.length == 1 &&
        root.children.first is ScriptingVNode) {
      return prefersFullBleedViewport(root.children.first as ScriptingVNode);
    }
    return false;
  }

  /// Strict Dart-layer allowlist for external `<VideoPlayer>` playback URLs
  /// (defense-in-depth alongside Apple native `device.openUrl` filtering).
  ///
  /// Only permits valid `http` / `https` URLs with a non-empty host and no
  /// ASCII/C1 control characters; explicitly blocks `file:`, `smb:`, `ssh:`,
  /// `afp:`, `javascript:`, `data:`, empty scheme, empty host, and control chars.
  static bool isAllowedExternalVideoUrl(String? rawUrl) {
    if (rawUrl == null || rawUrl.isEmpty) return false;
    for (final unit in rawUrl.codeUnits) {
      if (unit < 0x20 || unit == 0x7F || (unit >= 0x80 && unit <= 0x9F)) {
        return false;
      }
    }
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme || !uri.hasAuthority) return false;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return false;
    if (!trimmed.toLowerCase().startsWith('$scheme://')) return false;
    final host = uri.host.trim();
    if (host.isEmpty ||
        host.contains('/') ||
        host.contains('\\') ||
        RegExp(r'\s').hasMatch(host)) {
      return false;
    }
    return true;
  }

  @override
  State<ScriptingVNodeRenderer> createState() => _ScriptingVNodeRendererState();
}

class _ScriptingVNodeRendererState extends State<ScriptingVNodeRenderer> {
  final List<_NavPushedRoute> _navStack = <_NavPushedRoute>[];
  int _nextRouteSeq = 0;

  void _pushDestination(String title, ScriptingVNode dest) {
    setState(() {
      _navStack.add(
        _NavPushedRoute(
          id: 'r-${++_nextRouteSeq}',
          title: title,
          node: dest,
        ),
      );
    });
    GbMiniAppFloatingOverlay.requestAvoidanceRecheck(context);
  }

  void _popDestination() {
    if (_navStack.isEmpty) return;
    setState(() => _navStack.removeLast());
    GbMiniAppFloatingOverlay.requestAvoidanceRecheck(context);
  }

  String _resolveRootTitle(ScriptingVNode root, {int depth = 3}) {
    final direct = root.props['navigationTitle']?.toString().trim();
    if (direct != null && direct.isNotEmpty) return direct;
    if (depth <= 0) return '返回';
    for (final child in root.children) {
      if (child is ScriptingVNode) {
        final found = _resolveRootTitle(child, depth: depth - 1);
        if (found != '返回') return found;
      }
    }
    return '返回';
  }

  @override
  Widget build(BuildContext context) {
    final rootTitle = _resolveRootTitle(widget.node);
    return ScriptingNestedNavHost(
      rootTitle: rootTitle,
      tier: widget.tier,
      onPop: _popDestination,
      rootBuilder: (ctx) => _ScNodeWidget(
        node: widget.node,
        engine: widget.engine,
        tier: widget.tier,
        onPushRoute: _pushDestination,
        onCopied: widget.onCopied,
      ),
      entries: [
        for (final pushed in _navStack)
          ScriptingNavEntry(
            id: pushed.id,
            title: pushed.title,
            builder: (ctx) => _ScNodeWidget(
              node: pushed.node,
              engine: widget.engine,
              tier: widget.tier,
              onPushRoute: _pushDestination,
              onCopied: widget.onCopied,
            ),
          ),
      ],
    );
  }
}

class _NavPushedRoute {
  const _NavPushedRoute({
    required this.id,
    required this.title,
    required this.node,
  });
  final String id;
  final String title;
  final ScriptingVNode node;
}

class _ScNodeWidget extends StatelessWidget {
  const _ScNodeWidget({
    required this.node,
    required this.engine,
    required this.tier,
    required this.onPushRoute,
    this.onCopied,
    this.inheritedForeground,
    this.insideHorizontal = false,
    this.suppressSearchable = false,
  });

  final ScriptingVNode node;
  final ScriptingEngine engine;
  final GrassBagGlassTier tier;
  final void Function(String title, ScriptingVNode destination) onPushRoute;
  final ValueChanged<String>? onCopied;
  final Color? inheritedForeground;
  final bool insideHorizontal;
  final bool suppressSearchable;

  Map<String, Object?> get props => node.props;

  Widget _renderChild(
    Object? raw, {
    Color? fg,
    bool inHorizontal = false,
    bool suppressSearch = false,
  }) {
    if (raw == null || raw is bool) return const SizedBox.shrink();
    if (raw is ScriptingVNode) {
      return _ScNodeWidget(
        node: raw,
        engine: engine,
        tier: tier,
        onPushRoute: onPushRoute,
        onCopied: onCopied,
        inheritedForeground: fg ?? inheritedForeground,
        insideHorizontal: inHorizontal,
        suppressSearchable: suppressSearch || suppressSearchable,
      );
    }
    return _buildPlainText(raw.toString(), fg: fg ?? inheritedForeground);
  }

  Widget _buildPlainText(String text, {Color? fg}) {
    return Builder(
      builder: (ctx) {
        final t = GrassBagTokens.of(ctx);
        return Text(
          text,
          style: TextStyle(
            fontSize: 17.0,
            fontWeight: FontWeight.w400,
            letterSpacing: -0.41,
            height: 22.0 / 17.0,
            color: fg ?? t.text,
          ),
        );
      },
    );
  }

  String _collectText(List<Object?> items) {
    final sb = StringBuffer();
    for (final item in items) {
      if (item == null || item is bool) continue;
      if (item is ScriptingVNode) {
        if (item.tag == 'Text' || item.isFragment) {
          sb.write(_collectText(item.children));
        } else if (item.props['title'] != null) {
          sb.write(item.props['title'].toString());
        } else if (item.children.isNotEmpty) {
          sb.write(_collectText(item.children));
        }
      } else {
        sb.write(item.toString());
      }
    }
    return sb.toString();
  }

  Object? _callbackProp(List<String> keys) {
    for (final k in keys) {
      final v = props[k];
      if (v is ScriptingCallable) return v;
    }
    return null;
  }

  void _fire(Object? cb, [List<Object?> args = const []]) {
    if (cb == null) return;
    unawaited(engine.invokeCallback(cb, args));
  }

  ScriptingObservable? _extractObservable(Object? raw) {
    if (raw is Map && raw['__gb_observable__'] is ScriptingObservable) {
      return raw['__gb_observable__'] as ScriptingObservable;
    }
    return null;
  }

  Object? _unwrapProp(Object? raw) {
    final obs = _extractObservable(raw);
    return obs != null ? obs.value : raw;
  }

  double? _asDouble(Object? raw) {
    final v = _unwrapProp(raw);
    if (v is num) return v.toDouble();
    if (v is String) {
      final s = v.trim().toLowerCase();
      if (s == 'infinity' || s == '+infinity') return double.infinity;
      if (s == '-infinity') return double.negativeInfinity;
      return double.tryParse(s);
    }
    return null;
  }

  bool _asBool(Object? raw, {bool fallback = false}) {
    final v = _unwrapProp(raw);
    if (v is bool) return v;
    if (v is num) return v != 0;
    if (v is String) {
      final l = v.trim().toLowerCase();
      if (l == 'true' || l == '1') return true;
      if (l == 'false' || l == '0') return false;
    }
    return fallback;
  }

  Widget _buildSearchBarFromConfig(BuildContext context, Map searchCfg) {
    final rawVal = searchCfg['value'] ?? searchCfg['text'];
    final obs = _extractObservable(rawVal);
    final strVal = (_unwrapProp(rawVal) ?? '').toString();
    final placeholder = (searchCfg['prompt'] ?? searchCfg['placeholder'] ?? '搜索…').toString();
    final onChangedCb = searchCfg['onChanged'] ?? searchCfg['onChange'];
    final onSubmitCb = searchCfg['onSubmit'] ?? searchCfg['onSubmitted'];
    return _ScIos27SearchBar(
      value: strVal,
      placeholder: placeholder,
      tier: tier,
      onChanged: (v) {
        obs?.setValue(v);
        if (onChangedCb != null) _fire(onChangedCb, [v]);
      },
      onSubmitted: onSubmitCb != null ? (v) => _fire(onSubmitCb, [v]) : null,
    );
  }

  GbSemanticTone _asTone(Object? raw, {GbSemanticTone fallback = GbSemanticTone.neutral}) {
    final s = raw?.toString().trim().toLowerCase() ?? '';
    return switch (s) {
      'accent' || 'primary' || 'blue' || 'indigo' || 'info' => GbSemanticTone.accent,
      'ok' || 'good' || 'success' || 'green' || 'emerald' => GbSemanticTone.ok,
      'warn' || 'warning' || 'orange' || 'amber' || 'yellow' => GbSemanticTone.warn,
      'err' || 'error' || 'danger' || 'red' || 'destructive' => GbSemanticTone.error,
      'muted' || 'secondary' || 'gray' => GbSemanticTone.muted,
      _ => fallback,
    };
  }

  @override
  Widget build(BuildContext context) {
    if (engine.restrictedPreview && !node.previewSafe) {
      return Text('${engine.isolationLabel}：${node.tag}', style: TextStyle(color: GrassBagTokens.of(context).text3));
    }
    if (_asBool(props['hidden'])) return const SizedBox.shrink();

    final rawScheme = props['preferredColorScheme']?.toString().trim().toLowerCase();
    final forcedBrightness = rawScheme == 'dark'
        ? Brightness.dark
        : (rawScheme == 'light' ? Brightness.light : null);
    final parentTokens = GrassBagTokens.of(context);
    if (forcedBrightness != null &&
        ((forcedBrightness == Brightness.dark) != parentTokens.isDark)) {
      final forcedTheme =
          GrassBagTokens.resolve(parentTokens.accent, forcedBrightness).toMaterialTheme();
      return Theme(
        data: forcedTheme,
        child: Builder(builder: (themedCtx) => _buildWithContext(themedCtx)),
      );
    }
    return _buildWithContext(context);
  }

  Widget _buildWithContext(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final backend = GrassBagUiAdapter.of(context);
    final fgOverride = GrassBagUiAdapter.resolveColor(
      props['foregroundStyle'] ?? props['foregroundColor'] ?? props['color'],
      t,
    );
    final effectiveFg = fgOverride ?? inheritedForeground;

    Widget core;
    if (node.isFragment) {
      final kids = [
        for (final c in node.children)
          if (c != null && c is! bool) c,
      ];
      core = kids.length == 1
          ? _renderChild(kids.first, fg: effectiveFg)
          : _buildVStack(context, t, spacing: 8, fg: effectiveFg);
    } else {
      switch (node.tag) {
        case 'ThemeProvider':
          core = _buildThemeProvider(context, t, effectiveFg);
        case 'Navigation' || 'NavigationStack' || 'NavigationView':
          core = _buildNavigationStack(context, t, effectiveFg);
        case 'NavigationSplitView':
          core = _buildNavigationSplitView(context, t, effectiveFg);
        case 'NavigationLink':
          core = _buildNavigationLink(context, t, backend, effectiveFg);
        case 'Toolbar' || 'ToolbarItem' || 'ToolbarItemGroup' || 'DefaultToolbarItem':
          core = _buildHStack(context, t, fg: effectiveFg);
        case 'ToolbarSpacer':
          core = _buildSpacer();
        case 'Group':
          final groupKids = [
            for (final c in node.children)
              if (c != null && c is! bool) c,
          ];
          core = groupKids.length == 1
              ? _renderChild(groupKids.first, fg: effectiveFg)
              : _buildVStack(context, t, fg: effectiveFg);
        case 'VStack' || 'LazyVStack' || 'ArrangementView' || 'AccessoryWidgetBackground' || 'ExternalDisplayContent' || 'TabSection':
          core = _buildVStack(context, t, fg: effectiveFg);
        case 'ControlGroup':
          core = _buildControlGroup(context, t, effectiveFg);
        case 'HStack' || 'LazyHStack':
          core = _buildHStack(context, t, fg: effectiveFg);
        case 'ZStack':
          core = _buildZStack(context, t, effectiveFg);
        case 'LazyVGrid' || 'Grid' || 'MetricGrid':
          core = _buildGrid(context, t, effectiveFg);
        case 'FlowLayout':
          core = _buildFlowLayout(context, t, effectiveFg);
        case 'LazyHGrid':
          core = _buildHorizontalGrid(context, t, effectiveFg);
        case 'GridRow':
          core = _buildHStack(context, t, fg: effectiveFg);
        case 'GeometryReader':
          core = _buildGeometryReader(context, t, effectiveFg);
        case 'ScrollViewReader':
          core = _buildScrollViewReader(context, t, effectiveFg);
        case 'EnvironmentValuesReader':
          core = _buildEnvironmentValuesReader(context, t, effectiveFg);
        case 'NamespaceReader':
          core = _buildNamespaceReader(context, t, effectiveFg);
        case 'GlassEffectContainer':
          core = _buildGlassEffectContainer(context, t, effectiveFg);
        case 'ScrollView':
          core = _buildScrollView(context, t, effectiveFg);
        case 'List' || 'Form':
          core = _buildListOrForm(context, t, effectiveFg);
        case 'Section' || 'GroupBox' || 'Card':
          core = _buildSectionOrCard(context, t, backend, effectiveFg);
        case 'DisclosureGroup':
          core = _buildDisclosureGroup(context, t, backend, effectiveFg);
        case 'LabeledContent':
          core = _buildLabeledContent(context, t, effectiveFg);
        case 'TabView':
          core = _ScriptingTabView(
            node: node,
            engine: engine,
            tier: tier,
            onPushRoute: onPushRoute,
            onCopied: onCopied,
          );
        case 'Tab':
          final tabKids = [
            for (final c in node.children)
              if (c != null && c is! bool) c,
          ];
          final ownsScroll = tabKids.length == 1 &&
              tabKids.first is ScriptingVNode &&
              _childOwnsScrollOrFullBleed(tabKids.first as ScriptingVNode);
          if (ownsScroll) {
            core = _renderChild(tabKids.first, fg: effectiveFg);
          } else {
            final rawTabBody = tabKids.length == 1
                ? _renderChild(tabKids.first, fg: effectiveFg)
                : _buildVStack(context, t, spacing: 10, fg: effectiveFg);
            core = LayoutBuilder(
              builder: (ctx, box) {
                if (!box.hasBoundedHeight) return rawTabBody;
                return SingleChildScrollView(
                  keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                  physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
                  padding: EdgeInsets.fromLTRB(
                    16,
                    MediaQuery.paddingOf(ctx).top + 14,
                    16,
                    math.max(24.0, MediaQuery.paddingOf(ctx).bottom + 18.0),
                  ),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: box.maxWidth >= 760.0 ? 740.0 : double.infinity,
                      ),
                      child: rawTabBody,
                    ),
                  ),
                );
              },
            );
          }
        case 'ForEach':
          core = _buildForEach(context, t, effectiveFg);
        case 'ReorderableList' || 'ReorderableForEach':
          core = _buildReorderableList(context, t, effectiveFg);
        case 'Text':
          core = _buildText(context, t, effectiveFg);
        case 'TimerText' || 'DateLabel' || 'DateRangeLabel' || 'DateIntervalLabel' || 'TimerIntervalLabel':
          core = _buildTimeBasedLabel(context, t, backend, effectiveFg);
        case 'Label':
          core = _buildLabel(context, t, effectiveFg);
        case 'Markdown':
          core = SduiNodeRenderer(
            node: <String, dynamic>{
              'type': 'markdown',
              'text': (props['content'] ?? props['text'] ?? _collectText(node.children)).toString(),
            },
            tier: tier,
            onAction: (_, __) => null,
            onCopied: onCopied,
          );
        case 'Image' || 'AsyncImage' || 'AnimatedImage' || 'AnimatedGif' || 'AnimatedFrames':
          core = _buildImage(context, t, effectiveFg);
        case 'Color':
          core = _buildColorView(context, t, effectiveFg);
        case 'LinearGradient' || 'RadialGradient' || 'AngularGradient':
          core = _buildGradientView(context, t, backend, effectiveFg);
        case 'Button' || 'EditButton' || 'ControlWidgetButton':
          core = _buildButton(context, t, backend, effectiveFg);
        case 'Link':
          core = _buildLink(context, t, backend);
        case 'ShareLink':
          core = _buildShareLink(context, t, backend);
        case 'Toggle' || 'ControlWidgetToggle':
          core = _buildToggle(context, t, backend);
        case 'TextField' || 'SecureField' || 'TextEditor':
          core = _buildTextField(context, backend);
        case 'SearchBar':
          core = _buildSearchBar(context, backend);
        case 'Slider':
          core = _buildSlider(context, t, backend);
        case 'Stepper':
          core = _buildStepper(context, backend);
        case 'Picker' || 'MultiPicker' || 'MultiColumnsPicker':
          core = _buildPicker(context, backend);
        case 'SegmentedControl':
          core = _buildSegmented(context, backend);
        case 'DatePicker':
          core = _buildDatePicker(context, backend);
        case 'ColorPicker':
          core = _buildColorPicker(context, backend);
        case 'ProgressView':
          core = _buildProgressView(context, t, backend);
        case 'Gauge':
          core = _buildGauge(context, t, backend);
        case 'Spacer' || 'ToolbarSpacer':
          core = _buildSpacer();
        case 'NavigationDestination' || 'DefaultToolbarItem':
          core = const SizedBox.shrink();
        case 'Divider':
          core = Divider(height: 1, thickness: 0.7, color: t.sep);
        case 'Menu':
          core = _buildMenu(context, t, backend);
        case 'ContentUnavailableView' || 'EmptyState':
          core = _buildEmptyView(context, t, backend);
        case 'WebView':
          core = _buildWebView(context, backend);
        case 'VideoPlaybackView' || 'VideoPlaybackPlayer' || 'AVPlayerView' || 'VideoPlayer' || 'VideoPreviewView' || 'CaptureVideoPreviewView' || 'VideoRecorderPreviewView' || 'SampleBufferView':
          core = _buildVideoPlaybackView(context, t, backend);
        case 'Editor':
          core = _buildOfficialEditorView(context, t);
        case 'DirectoryBrowserView':
          core = _buildDirectoryBrowserView(context, t);
        case 'Map' || 'MapReader':
          core = _buildMapView(context, t, effectiveFg);
        case 'Marker' || 'Annotation' || 'MapCircle' || 'MapPolyline' || 'MapPolygon' || 'MapCompass' || 'MapScaleView' || 'MapPitchToggle' || 'MapUserLocationButton' || 'LookAroundPreview':
          core = _buildMapOverlayItem(context, t, effectiveFg);
        case 'Chart' ||
            'BarChart' ||
            'BarStackChart' ||
            'Bar1DChart' ||
            'BarGanttChart' ||
            'LineChart' ||
            'LineCategoryChart' ||
            'LinePlot' ||
            'AreaChart' ||
            'AreaStackChart' ||
            'AreaPlot' ||
            'RangeAreaChart' ||
            'PieChart' ||
            'DonutChart' ||
            'PointChart' ||
            'PointCategoryChart' ||
            'Point1DChart' ||
            'RuleChart' ||
            'RuleLineForLabelChart' ||
            'RuleLineForValueChart' ||
            'RectChart' ||
            'RectAreaChart' ||
            'HeatMapChart':
          core = _buildChart(context, t, backend);
        case 'Canvas' || 'TimelineCanvas':
          core = _buildCanvas(context, t, backend);
        case 'PathShape' || 'CustomShape':
          core = _buildPath2dShape(context, t, effectiveFg);
        case 'AirPlayRoutePicker' || 'AudioUnitView' || 'LivePhotoView' || 'LiveTextView' || 'RealityView':
          core = _buildNativeMediaCapabilityPlaceholder(context, t, node.tag);
        case 'Table':
          core = _buildTable(context, t, backend);
        case 'LiveActivityUI':
          core = _buildLiveActivity(context, t, backend, effectiveFg);
        case 'LiveActivityUIExpandedLeading' ||
            'LiveActivityUIExpandedTrailing' ||
            'LiveActivityUIExpandedCenter' ||
            'LiveActivityUIExpandedBottom' ||
            'LiveActivityUICompactLeading' ||
            'LiveActivityUICompactTrailing' ||
            'LiveActivityUIMinimal':
          core = _buildHStack(context, t, fg: effectiveFg);
        case 'WidgetPreview':
          core = _buildWidgetPreview(context, t, effectiveFg);
        case 'RatingStars':
          core = _buildRatingStars(context, t, backend);
        case 'Rectangle' || 'RoundedRectangle' || 'UnevenRoundedRectangle' || 'ConcentricRectangle' || 'Circle' || 'Capsule' || 'Ellipse' || 'Shape':
          core = _buildShape(context, t, backend, effectiveFg);
        case 'EmptyView':
          core = const SizedBox.shrink();

        // GrassBag Extended Flagship Components
        case 'HeroCard':
          core = _buildHeroCard(context, t, backend);
        case 'MetricCard':
          core = _buildMetricCard(context, t, backend);
        case 'Badge':
          core = _buildBadge(context, backend);
        case 'AlertBanner':
          core = backend.buildAlert(
            context,
            title: props['title']?.toString(),
            message: (props['message'] ?? props['text'] ?? _collectText(node.children)).toString(),
            tone: _asTone(props['tone'], fallback: GbSemanticTone.warn),
          );
        case 'Sparkline':
          core = _buildSparkline(context, t, backend);
        case 'Timeline':
          core = _buildTimeline(context, t, backend);
        case 'Avatar':
          core = backend.buildAvatar(
            context,
            label: (props['label'] ?? props['initials'] ?? 'GB').toString(),
            imageUrl: props['imageUrl']?.toString() ?? props['url']?.toString(),
            size: _asDouble(props['size']) ?? 40.0,
            color: GrassBagUiAdapter.resolveColor(props['color'] ?? props['tint'], t),
            online: _asBool(props['online']),
          );
        case 'QrCode' || 'QRImage':
          core = backend.buildQrCode(
            context,
            data: (props['data'] ?? props['text'] ?? props['content'] ?? props['value'] ?? _collectText(node.children)).toString(),
            size: _asDouble(props['size']) ?? 168.0,
            foregroundColor: GrassBagUiAdapter.resolveColor(props['color'] ?? props['foregroundColor'], t),
            backgroundColor: GrassBagUiAdapter.resolveColor(props['backgroundColor'], t),
            caption: props['caption']?.toString() ?? props['label']?.toString(),
          );
        case 'CodeBlock':
          core = backend.buildCodeBlock(
            context,
            code: (props['code'] ?? props['text'] ?? _collectText(node.children)).toString(),
            language: (props['language'] ?? props['lang'] ?? '').toString(),
            onCopied: () => onCopied?.call('代码片段'),
          );
        case 'Mermaid':
          core = backend.buildMermaid(
            context,
            source: (props['source'] ?? props['code'] ?? _collectText(node.children)).toString(),
            height: _asDouble(props['height']) ?? 240.0,
          );
        case 'SvgView' || 'SVG':
          core = backend.buildSvg(
            context,
            svgMarkup: (props['code'] ?? props['svg'] ?? props['markup'] ?? _collectText(node.children)).toString(),
            height: _asDouble(props['height']) ?? 180.0,
          );
        case 'TtsBar':
          core = backend.buildTtsBar(
            context,
            text: (props['text'] ?? _collectText(node.children)).toString(),
            title: (props['title'] ?? '语音朗读').toString(),
          );
        case 'Chip':
          core = _buildSingleChip(context, t);
        case 'Chips':
          core = _buildChips(context, backend);
        case 'KvList':
          core = _buildKvList(context, t);
        case 'AnimatedNumber':
          core = _buildAnimatedNumber(context, t);
        case 'FloatingActionBar':
          core = _buildFloatingActionBar(context, t, effectiveFg);
        case 'MediaCard':
          core = _buildMediaCard(context, t, effectiveFg);
        case 'AudioPlayerBar':
          core = _buildAudioPlayerBar(context, t);
        case 'ToastBanner' || 'Toast':
          core = _buildToastBanner(context, t);
        case 'Skeleton':
          core = _buildSkeleton(context, t);
        default:
          // Graceful fallback for any unknown custom or HTML-like tag: render children vertically
          core = node.children.isEmpty
              ? const SizedBox.shrink()
              : _buildVStack(context, t, spacing: 6, fg: effectiveFg);
      }
    }

    return _applyModifiers(context, t, core);
  }

  // ---------------------------------------------------------------------------
  // ---------------------------------------------------------------------------
  // ThemeProvider -> MiniAppThemeScope bridge & Layout / Navigation Primitives
  // ---------------------------------------------------------------------------

  Widget _buildThemeProvider(
    BuildContext context,
    GrassBagTokens t,
    Color? fg,
  ) {
    final parentTheme = resolveMiniAppShellTheme(context, tier: tier);
    final rawMap = <String, dynamic>{};
    void absorb(Object? source) {
      if (source is! Map) return;
      for (final entry in source.entries) {
        rawMap[entry.key.toString()] = entry.value;
      }
    }

    absorb(props['value']);
    absorb(props['theme']);
    const directKeys = <String>[
      'preset',
      'surfaceStyle',
      'colorScheme',
      'accentColor',
      'accent',
      'glassBlur',
      'glassOpacity',
      'radiusScale',
      'typographyScale',
      'density',
      'fontFamily',
      'allowUserOverride',
      'lightPalette',
      'darkPalette',
      'background',
    ];
    for (final k in directKeys) {
      if (props.containsKey(k) && props[k] != null) {
        rawMap[k] = props[k];
      }
    }

    final overrideConfig = rawMap.isEmpty
        ? null
        : MiniAppThemeConfig.tryParse(rawMap);
    final explicitReduceMotion = props['reduceMotion'] ??
        props['reducedMotion'] ??
        rawMap['reduceMotion'] ??
        rawMap['reducedMotion'];
    final effectiveReduceMotion = explicitReduceMotion != null
        ? _asBool(explicitReduceMotion, fallback: parentTheme.reduceMotion)
        : parentTheme.reduceMotion;

    final switchedPreset = overrideConfig != null &&
        rawMap.containsKey('preset') &&
        overrideConfig.preset != parentTheme.preset;
    final baseConfig = switchedPreset
        ? MiniAppThemeConfig(
            preset: overrideConfig.preset,
            colorScheme: parentTheme.isDark
                ? MiniAppColorSchemePreference.dark
                : MiniAppColorSchemePreference.light,
            density: parentTheme.density,
            allowUserOverride: parentTheme.allowUserOverride,
          )
        : MiniAppThemeConfig(
            preset: parentTheme.preset,
            surfaceStyle: parentTheme.requestedSurfaceStyle,
            colorScheme: parentTheme.isDark
                ? MiniAppColorSchemePreference.dark
                : MiniAppColorSchemePreference.light,
            accentColor:
                MiniAppThemeColorUtils.toCssColor(parentTheme.colors.primary),
            glassBlur: parentTheme.surface.glassBlur,
            glassOpacity: parentTheme.surface.glassOpacity,
            radiusScale: parentTheme.radiusScale,
            typographyScale: parentTheme.typographyScale,
            density: parentTheme.density,
            fontFamily: parentTheme.fontFamily,
            allowUserOverride: parentTheme.allowUserOverride,
          );

    final derivedTheme = MiniAppThemeResolver.resolve(
      config: baseConfig,
      runtimeOverride: overrideConfig,
      hostBrightness: parentTheme.brightness,
      hostTokens: Theme.of(context).extension<GrassBagTokens>(),
      hostGlassTier: tier,
      highContrast: parentTheme.highContrast,
      reduceTransparency: parentTheme.reduceTransparency,
      reduceMotion: effectiveReduceMotion,
    );

    final kids = [
      for (final c in node.children)
        if (c != null && c is! bool) c,
    ];
    Widget inner = kids.length == 1
        ? _renderChild(kids.first, fg: fg)
        : _buildVStack(context, t, spacing: 8, fg: fg);

    if (derivedTheme.isDark != t.isDark) {
      final forcedTokens = GrassBagTokens.resolve(
        t.accent,
        derivedTheme.brightness,
        highContrast: derivedTheme.highContrast,
      );
      inner = Theme(
        data: forcedTokens.toMaterialTheme(),
        child: inner,
      );
    }

    return MiniAppThemeScope(
      theme: derivedTheme,
      child: inner,
    );
  }

  Widget _buildNavigationStack(BuildContext context, GrassBagTokens t, Color? fg) {
    final shellTheme = resolveMiniAppShellTheme(context, tier: tier);
    final navTitle = props['navigationTitle']?.toString() ??
        _findDescendantProp(node.children, 'navigationTitle')?.toString();
    final displayMode = ScriptingNavTitleDisplayMode.parse(
      props['navigationBarTitleDisplayMode'] ??
          _findDescendantProp(node.children, 'navigationBarTitleDisplayMode') ??
          'large',
    );
    final navHidden = _asBool(props['navigationBarHidden']) ||
        _asBool(_findDescendantProp(node.children, 'navigationBarHidden')) ||
        (props['toolbarVisibility']?.toString().toLowerCase() == 'hidden');
    final toolbarRaw = props['toolbar'] ?? _findDescendantProp(node.children, 'toolbar');
    final searchCfg = props['searchable'] ?? _findDescendantProp(node.children, 'searchable');

    final leadingItems = _extractToolbarSlot(toolbarRaw, const ['topBarLeading', 'navigation', 'cancellationAction']);
    final trailingItems = _extractToolbarSlot(toolbarRaw, const ['topBarTrailing', 'primaryAction', 'confirmationAction', 'destructiveAction']);
    final principalItems = _extractToolbarSlot(toolbarRaw, const ['principal']);
    final bottomBarItems = _extractToolbarSlot(toolbarRaw, const ['bottomBar']);
    final directToolbar = toolbarRaw is ScriptingVNode ? toolbarRaw : null;

    final hasNavBar = !navHidden &&
        ((navTitle != null && navTitle.trim().isNotEmpty) ||
            leadingItems.isNotEmpty ||
            trailingItems.isNotEmpty ||
            principalItems.isNotEmpty ||
            directToolbar != null);

    final validChildren = [
      for (final c in node.children)
        if (c != null && c is! bool) c,
    ];
    final singleZStack = validChildren.length == 1 &&
        validChildren.first is ScriptingVNode &&
        (validChildren.first as ScriptingVNode).tag == 'ZStack';

    final leadingWidgets = <Widget>[
      for (final item in leadingItems)
        _renderToolbarItem(context, t, item, fg: fg),
    ];
    final trailingWidgets = <Widget>[
      for (final item in trailingItems)
        _renderToolbarItem(context, t, item, fg: fg),
      if (directToolbar != null)
        _renderChild(directToolbar, fg: fg, inHorizontal: true),
    ];
    final Widget? principalWidget = principalItems.isNotEmpty
        ? Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final p in principalItems)
                _renderToolbarItem(context, t, p, fg: fg),
            ],
          )
        : null;
    final Widget? searchBarWidget =
        searchCfg is Map ? _buildSearchBarFromConfig(context, searchCfg) : null;

    Widget buildBody() {
      final hoistSearch = searchCfg is Map;
      if (validChildren.length == 1) {
        return _renderChild(validChildren.first, fg: fg, suppressSearch: hoistSearch);
      }
      return _buildVStack(context, t, spacing: 12, fg: fg);
    }

    final botSafeInset = MediaQuery.paddingOf(context).bottom;
    final bottomGlassTier = resolveMiniAppFloatingGlassTier(shellTheme, tier: tier);
    final usesBottomGlass = bottomGlassTier != GrassBagGlassTier.solid;
    final bottomBarRow = Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        for (final b in bottomBarItems)
          _renderToolbarItem(context, t, b, fg: fg),
      ],
    );
    final bottomBarPad = EdgeInsets.fromLTRB(
      16,
      8,
      16,
      math.max(10.0, botSafeInset + 6.0),
    );
    final Widget? bottomBarWidget = bottomBarItems.isNotEmpty
        ? GbMiniAppAvoidanceRegion(
            weight: 3.5,
            label: 'nav_bottom_bar',
            child: usesBottomGlass
                ? GrassBagGlass(
                    tier: bottomGlassTier,
                    borderRadius: 0.0,
                    clearGlass: false,
                    padding: bottomBarPad,
                    clipBehavior: Clip.antiAlias,
                    child: bottomBarRow,
                  )
                : Container(
                    padding: bottomBarPad,
                    decoration: BoxDecoration(
                      color: shellTheme.colors.surfaceSolid,
                      border: Border(
                        top: BorderSide(
                          color: shellTheme.highContrast
                              ? shellTheme.colors.borderStrong
                              : shellTheme.colors.border,
                          width: shellTheme.surface.borderWidth,
                        ),
                      ),
                    ),
                    child: bottomBarRow,
                  ),
          )
        : null;

    final bool singleOwnsScroll = validChildren.length == 1 &&
        validChildren.first is ScriptingVNode &&
        _childOwnsScrollOrFullBleed(validChildren.first as ScriptingVNode);

    if (!hasNavBar && searchBarWidget == null && bottomBarWidget == null && singleOwnsScroll) {
      return buildBody();
    }

    return LayoutBuilder(
      builder: (ctx, box) {
        final bounded = box.hasBoundedHeight;
        final body = buildBody();
        if (bounded && singleZStack) {
          final znode = validChildren.first as ScriptingVNode;
          final zKids = [
            for (final c in znode.children)
              if (c != null && c is! bool) c,
          ];
          final backdrops = <Widget>[];
          final fgKids = <Widget>[];
          for (final c in zKids) {
            if (c is ScriptingVNode && _isFullBleedBackdrop(c)) {
              backdrops.add(Positioned.fill(child: _renderChild(c, fg: fg)));
            } else {
              fgKids.add(_renderChild(c, fg: fg, suppressSearch: searchCfg is Map));
            }
          }
          if (backdrops.isNotEmpty) {
            final fgContent = fgKids.length == 1
                ? fgKids.first
                : Stack(
                    fit: StackFit.passthrough,
                    alignment: _parseAlignment(znode.props['alignment']),
                    children: fgKids,
                  );
            return Stack(
              fit: StackFit.expand,
              children: [
                ...backdrops,
                ScriptingCollapsibleNavBar(
                  title: navTitle,
                  displayMode: displayMode,
                  leading: leadingWidgets,
                  trailing: trailingWidgets,
                  principal: principalWidget,
                  searchBar: searchBarWidget,
                  bottomBar: bottomBarWidget,
                  tier: tier,
                  hasNavBar: hasNavBar,
                  bounded: true,
                  translucentOverBackdrop: true,
                  extendBodyBehindBar: false,
                  child: fgContent,
                ),
              ],
            );
          }
        }

        if (!bounded) {
          return ScriptingCollapsibleNavBar(
            title: navTitle,
            displayMode: displayMode,
            leading: leadingWidgets,
            trailing: trailingWidgets,
            principal: principalWidget,
            searchBar: searchBarWidget,
            bottomBar: bottomBarWidget,
            tier: tier,
            hasNavBar: hasNavBar,
            bounded: false,
            extendBodyBehindBar: false,
            child: body,
          );
        }

        if (singleOwnsScroll) {
          return ScriptingCollapsibleNavBar(
            title: navTitle,
            displayMode: displayMode,
            leading: leadingWidgets,
            trailing: trailingWidgets,
            principal: principalWidget,
            searchBar: searchBarWidget,
            bottomBar: bottomBarWidget,
            tier: tier,
            hasNavBar: hasNavBar,
            bounded: true,
            extendBodyBehindBar: false,
            child: body,
          );
        }

        return ScriptingCollapsibleNavBar(
          title: navTitle,
          displayMode: displayMode,
          leading: leadingWidgets,
          trailing: trailingWidgets,
          principal: principalWidget,
          searchBar: searchBarWidget,
          bottomBar: bottomBarWidget,
          tier: tier,
          hasNavBar: hasNavBar,
          bounded: true,
          extendBodyBehindBar: true,
          bodyBuilder: (scrollCtx, topReserved) => SingleChildScrollView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            physics: const BouncingScrollPhysics(
              parent: AlwaysScrollableScrollPhysics(),
            ),
            padding: EdgeInsets.fromLTRB(
              16,
              hasNavBar
                  ? topReserved + 8.0
                  : (MediaQuery.paddingOf(scrollCtx).top + 14.0),
              16,
              28 + MediaQuery.paddingOf(scrollCtx).bottom,
            ),
            child: Center(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: box.maxWidth >= 760.0 ? 740.0 : double.infinity,
                ),
                child: body,
              ),
            ),
          ),
        );
      },
    );
  }

  Object? _findDescendantProp(List<Object?> items, String key, {int depth = 3}) {
    if (depth < 0) return null;
    for (final c in items) {
      if (c is ScriptingVNode) {
        final v = c.props[key];
        if (v != null && (v is! String || v.trim().isNotEmpty)) return v;
        if (depth > 0 &&
            (c.tag == 'ZStack' ||
                c.tag == 'VStack' ||
                c.tag == 'Group' ||
                c.tag == 'ScrollView' ||
                c.tag == 'List' ||
                c.tag == 'Form' ||
                c.isFragment)) {
          final nested = _findDescendantProp(c.children, key, depth: depth - 1);
          if (nested != null) return nested;
        }
      }
    }
    return null;
  }

  List<ScriptingVNode> _extractToolbarSlot(Object? toolbarRaw, List<String> keys) {
    final out = <ScriptingVNode>[];
    if (toolbarRaw is! Map) return out;
    void collect(Object? item) {
      if (item is ScriptingVNode) {
        if (item.isFragment || item.tag == 'ToolbarItem' || item.tag == 'ToolbarItemGroup') {
          for (final ch in item.children) {
            collect(ch);
          }
        } else {
          out.add(item);
        }
      } else if (item is List) {
        for (final el in item) {
          collect(el);
        }
      }
    }

    for (final k in keys) {
      if (toolbarRaw.containsKey(k)) {
        collect(toolbarRaw[k]);
      }
    }
    return out;
  }

  Widget _renderToolbarItem(
    BuildContext context,
    GrassBagTokens t,
    ScriptingVNode item, {
    Color? fg,
  }) {
    // Compact Apple HIG toolbar pill for plain Buttons & EditButton inside nav bar
    if ((item.tag == 'Button' || item.tag == 'EditButton') &&
        (item.tag == 'EditButton' || item.props['title'] != null || item.props['systemImage'] != null) &&
        !item.children.any((c) => c is ScriptingVNode && c.tag != 'Text')) {
      final cb = item.props['action'] ?? item.props['onPress'] ?? item.props['onTap'];
      final label = (item.props['title'] ?? (item.tag == 'EditButton' ? '编辑' : '')).toString().trim();
      final sysImg = (item.props['systemImage'] ?? item.props['icon'])?.toString();
      final isDestructive = item.props['role']?.toString().toLowerCase() == 'destructive';
      final isProminent = item.props['buttonStyle']?.toString().toLowerCase() == 'borderedprominent';
      final explicitTint = GrassBagUiAdapter.resolveColor(item.props['tint'], t);
      final color = isDestructive ? t.err : (explicitTint ?? fg ?? t.primary);
      final prominentFg = color == t.primary
          ? t.onPrimary
          : MiniAppThemeColorUtils.accessibleOnColor(color);
      final iconOnly = sysImg != null && sysImg.isNotEmpty && label.isEmpty;
      final shellTheme = resolveMiniAppShellTheme(context, tier: tier);
      if (iconOnly && !isProminent) {
        return GbMiniAppAvoidanceRegion(
          weight: 3.0,
          label: 'toolbar_btn',
          child: ScriptingIos27GlassCircleButton(
            icon: GrassBagUiAdapter.resolveIcon(sysImg),
            size: 36,
            iconSize: 16.5,
            iconColor: color,
            tier: tier,
            theme: shellTheme,
            onTap: () => _fire(cb),
          ),
        );
      }
      final Widget pillBody = Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (sysImg != null && sysImg.isNotEmpty) ...[
            Icon(
              GrassBagUiAdapter.resolveIcon(sysImg),
              size: iconOnly ? 16 : 14.5,
              color: isProminent ? prominentFg : color,
            ),
            if (label.isNotEmpty) const SizedBox(width: 5),
          ],
          if (label.isNotEmpty)
            Text(
              label,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w600,
                letterSpacing: -0.15,
                color: isProminent ? prominentFg : color,
              ),
            ),
        ],
      );
      return GbMiniAppAvoidanceRegion(
        weight: 3.0,
        label: 'toolbar_btn',
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GrassBagSpringTap(
            haptic: true,
            pressedScale: 0.94,
            onTap: () => _fire(cb),
            child: isProminent
                ? Container(
                    height: 36,
                    constraints: BoxConstraints(minWidth: iconOnly ? 36 : 0),
                    padding: EdgeInsets.symmetric(horizontal: iconOnly ? 8 : 14),
                    decoration: ShapeDecoration(
                      color: color,
                      shape: iconOnly ? const CircleBorder() : const StadiumBorder(),
                    ),
                    child: pillBody,
                  )
                : ScriptingIos27GlassSurface(
                    theme: shellTheme,
                    tier: tier,
                    isPill: true,
                    height: 36,
                    blurSigma: 22.0,
                    lightTopAlpha: 0.74,
                    lightBottomAlpha: 0.56,
                    darkTopAlpha: 0.62,
                    darkBottomAlpha: 0.48,
                    padding: const EdgeInsets.symmetric(horizontal: 13),
                    alignment: Alignment.center,
                    child: pillBody,
                  ),
          ),
        ),
      );
    }
    return GbMiniAppAvoidanceRegion(
      weight: 3.0,
      label: 'toolbar_item',
      child: _renderChild(item, fg: fg, inHorizontal: true),
    );
  }

  bool _childOwnsScrollOrFullBleed(ScriptingVNode child) {
    const scrollOrFullTags = <String>{
      'ScrollView',
      'List',
      'Form',
      'ZStack',
      'TabView',
      'Navigation',
      'NavigationStack',
      'NavigationView',
      'NavigationSplitView',
      'Map',
      'MapReader',
      'WebView',
    };
    if (scrollOrFullTags.contains(child.tag)) return true;
    if ((child.isFragment || child.tag == 'Group' || child.tag == 'Tab') &&
        child.children.where((c) => c != null && c is! bool).length == 1) {
      final only = child.children.firstWhere((c) => c != null && c is! bool);
      if (only is ScriptingVNode) return _childOwnsScrollOrFullBleed(only);
    }
    return false;
  }

  bool _isFullBleedBackdrop(ScriptingVNode child) {
    if (_asBool(child.props['ignoresSafeArea'])) return true;
    final frame = child.props['frame'];
    if (frame is Map) {
      final mw = _asDouble(frame['maxWidth']);
      final mh = _asDouble(frame['maxHeight']);
      if (mw == double.infinity && mh == double.infinity) return true;
    }
    if (child.tag == 'Rectangle' ||
        child.tag == 'Color' ||
        child.tag == 'LinearGradient' ||
        child.tag == 'RadialGradient' ||
        child.tag == 'AngularGradient' ||
        child.tag == 'Map' ||
        child.tag == 'MapReader') {
      final hasFixedDim = _asDouble(child.props['width']) != null ||
          _asDouble(child.props['height']) != null ||
          (frame is Map && (frame['width'] != null || frame['height'] != null));
      if (!hasFixedDim) return true;
    }
    if (child.tag == 'ZStack') {
      final kids = child.children.whereType<ScriptingVNode>().toList();
      if (kids.isNotEmpty && kids.every(_isFullBleedBackdrop)) return true;
    }
    return false;
  }

  Widget _buildNavigationLink(
    BuildContext context,
    GrassBagTokens t,
    GbUiRenderBackend backend,
    Color? fg,
  ) {
    final rawTitle = props['title'];
    final rawLabel = props['label'];
    final title = (rawTitle is String ? rawTitle : _collectText(node.children)).trim();
    final subtitle = props['subtitle']?.toString();
    final iconName = (props['systemImage'] ?? props['icon'])?.toString();
    final dest = props['destination'];
    final plain = (props['buttonStyle'] ?? '').toString().toLowerCase() == 'plain';

    void handleTap() {
      if (dest is ScriptingVNode) {
        onPushRoute(title.isNotEmpty ? title : '详情', dest);
      } else {
        final cb = _callbackProp(['action', 'onTap', 'onPress']);
        if (cb != null) _fire(cb);
      }
    }

    final validChildren = [
      for (final c in node.children)
        if (c != null && c is! bool) c,
    ];
    final hasCustomVNode = rawLabel is ScriptingVNode ||
        validChildren.any((c) => c is ScriptingVNode && c.tag != 'Text');

    if (rawTitle == null && hasCustomVNode) {
      final Widget body = rawLabel is ScriptingVNode
          ? _renderChild(rawLabel, fg: fg)
          : (validChildren.length == 1
              ? _renderChild(validChildren.first, fg: fg)
              : _buildVStack(context, t, spacing: 6, fg: fg));
      return GbMiniAppAvoidanceRegion(
        weight: 2.2,
        label: 'nav_link',
        child: GrassBagSpringTap(
          haptic: true,
          onTap: handleTap,
          child: plain
              ? body
              : Row(
                  children: [
                    Expanded(child: body),
                    const SizedBox(width: 6),
                    Icon(CupertinoIcons.chevron_right, size: 14, color: t.text3),
                  ],
                ),
        ),
      );
    }

    return GbMiniAppAvoidanceRegion(
      weight: 2.2,
      label: 'nav_link',
      child: backend.buildListTile(
        context,
        leading: iconName != null && iconName.isNotEmpty
            ? GrassBagFrostedIconBadge(
                icon: GrassBagUiAdapter.resolveIcon(iconName),
                accent: GrassBagUiAdapter.resolveColor(props['tint'] ?? props['color'], t) ?? t.primary,
                size: 34,
                iconSize: 16.5,
              )
            : null,
        title: title.isNotEmpty ? title : '查看详情',
        subtitle: subtitle,
        showChevron: !plain,
        onTap: handleTap,
      ),
    );
  }

  Widget _buildVStack(
    BuildContext context,
    GrassBagTokens t, {
    double? spacing,
    Color? fg,
  }) {
    final gap = spacing ?? _asDouble(props['spacing']) ?? 8.0;
    final validChildren = [
      for (final c in node.children)
        if (c != null && c is! bool) c,
    ];
    final align = _parseCrossAlign(
      props['alignment'],
      fallback: CrossAxisAlignment.center,
    );
    final hasSpacer = validChildren.any((c) => c is ScriptingVNode && c.tag == 'Spacer');

    Widget buildColumn(bool expandSpacers) {
      final widgets = <Widget>[];
      var nonSpacerCount = 0;
      for (final c in validChildren) {
        if (c is ScriptingVNode && c.tag == 'Spacer') {
          final minLen = _asDouble(c.props['minLength']) ?? _asDouble(c.props['size']);
          if (expandSpacers) {
            if (minLen != null && minLen > 0) {
              widgets.add(
                Expanded(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minHeight: minLen),
                  ),
                ),
              );
            } else {
              widgets.add(const Spacer());
            }
          } else {
            widgets.add(SizedBox(height: minLen ?? 8.0));
          }
          continue;
        }
        if (nonSpacerCount > 0 && gap > 0) widgets.add(SizedBox(height: gap));
        nonSpacerCount++;
        widgets.add(_renderChild(c, fg: fg));
      }
      return Column(
        crossAxisAlignment: align,
        mainAxisSize: expandSpacers ? MainAxisSize.max : MainAxisSize.min,
        children: widgets,
      );
    }

    if (!hasSpacer) return buildColumn(false);
    return LayoutBuilder(
      builder: (_, box) => buildColumn(box.hasBoundedHeight),
    );
  }

  Widget _buildHStack(
    BuildContext context,
    GrassBagTokens t, {
    Color? fg,
    bool unboundedWidth = false,
  }) {
    final gap = _asDouble(props['spacing']) ?? 8.0;
    final align = _parseRowCrossAlign(props['alignment']);
    final validChildren = [
      for (final c in node.children)
        if (c != null && c is! bool) c,
    ];
    final hasSpacer = validChildren.any((c) => c is ScriptingVNode && c.tag == 'Spacer');
    final hasFlex = validChildren.any(
      (c) =>
          c is ScriptingVNode &&
          (((c.props['flex'] as num?)?.toInt() ?? 0) > 0 || _wantsFlexibleInRow(c)),
    );

    Widget buildRow(bool boundedWidth) {
      final canExpand = boundedWidth && !unboundedWidth;
      final children = <Widget>[];
      var nonSpacerCount = 0;

      for (final c in validChildren) {
        if (c is ScriptingVNode && c.tag == 'Spacer') {
          final minLen = _asDouble(c.props['minLength']) ?? _asDouble(c.props['size']);
          if (canExpand) {
            if (minLen != null && minLen > 0) {
              children.add(
                Expanded(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(minWidth: minLen),
                  ),
                ),
              );
            } else {
              children.add(const Spacer());
            }
          } else {
            children.add(SizedBox(width: minLen ?? 8.0));
          }
          continue;
        }
        if (nonSpacerCount > 0 && gap > 0) {
          children.add(SizedBox(width: gap));
        }
        nonSpacerCount++;
        final built = _renderChild(c, fg: fg, inHorizontal: true);
        final flexVal = c is ScriptingVNode ? (c.props['flex'] as num?)?.toInt() : null;
        if (canExpand && flexVal != null && flexVal > 0) {
          children.add(Expanded(flex: flexVal, child: built));
        } else if (canExpand && c is ScriptingVNode && _wantsFlexibleInRow(c)) {
          children.add(Flexible(child: built));
        } else {
          children.add(built);
        }
      }

      return Row(
        crossAxisAlignment: align,
        mainAxisSize: (canExpand && hasSpacer) ? MainAxisSize.max : MainAxisSize.min,
        children: children,
      );
    }

    if (unboundedWidth || (!hasSpacer && !hasFlex)) {
      return buildRow(!unboundedWidth);
    }
    return LayoutBuilder(
      builder: (_, box) => buildRow(box.hasBoundedWidth),
    );
  }

  bool _wantsFlexibleInRow(ScriptingVNode child) {
    final frame = child.props['frame'];
    if (frame is Map) {
      if (frame['width'] is num) return false;
      if (frame['maxWidth'] == double.infinity || frame['maxWidth'] == 'infinity') {
        return true;
      }
    }
    return const <String>{
      'Text',
      'VStack',
      'LazyVStack',
      'HStack',
      'ZStack',
      'Group',
      'Label',
      'LabeledContent',
      'NavigationLink',
      'TextField',
      'SecureField',
      'SearchBar',
      'Slider',
      'ProgressView',
      'Button',
      'Toggle',
      'Picker',
      'Menu',
      'MetricCard',
      'Card',
      'Section',
    }.contains(child.tag);
  }

  Widget _buildFlowLayout(BuildContext context, GrassBagTokens t, Color? fg) {
    final gap = _asDouble(props['spacing']) ?? 8.0;
    final runGap = _asDouble(props['lineSpacing'] ?? props['runSpacing']) ?? gap;
    final items = [
      for (final c in node.children)
        if (c != null && c is! bool) _renderChild(c, fg: fg),
    ];
    if (items.isEmpty) return const SizedBox.shrink();
    return Wrap(
      spacing: gap,
      runSpacing: runGap,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: items,
    );
  }

  Widget _buildVideoPlaybackView(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final ctrl = props['controller'] ?? props['player'];
    final rawUrl = (props['url'] ?? (ctrl is Map ? ctrl['url'] : null) ?? '').toString();
    final url = rawUrl.trim();
    final canOpenExternal = ScriptingVNodeRenderer.isAllowedExternalVideoUrl(rawUrl);
    final state = (ctrl is Map ? ctrl['state'] : null)?.toString() ?? 'idle';
    final title = (props['title'] ?? (url.isNotEmpty ? url.split('/').last : '视频播放器')).toString();
    return backend.buildCard(
      context,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(CupertinoIcons.play_rectangle_fill, size: 22, color: t.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w700, color: t.text),
                ),
              ),
              backend.buildBadge(context, label: state.toUpperCase(), tone: GbSemanticTone.accent),
            ],
          ),
          if (url.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              url,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11.5, color: t.text3),
            ),
            const SizedBox(height: 10),
            backend.buildButton(
              context,
              label: canOpenExternal ? '使用系统/外部播放器打开' : '链接协议受限（仅支持 http/https）',
              icon: canOpenExternal
                  ? CupertinoIcons.arrow_up_right_square
                  : CupertinoIcons.exclamationmark_shield,
              variant: canOpenExternal ? GbButtonVariant.primary : GbButtonVariant.secondary,
              height: 36,
              tier: tier,
              onTap: canOpenExternal
                  ? () {
                      if (!ScriptingVNodeRenderer.isAllowedExternalVideoUrl(rawUrl)) return;
                      unawaited(GrassBagNativeBridge.instance.openExternalUrl(url));
                    }
                  : null,
            ),
          ] else ...[
            const SizedBox(height: 8),
            Text(
              '就绪 · 等待视频流地址',
              style: TextStyle(fontSize: 12, color: t.text3),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildZStack(BuildContext context, GrassBagTokens t, Color? fg) {
    final alignment = _parseAlignment(props['alignment']);
    final validChildren = [
      for (final c in node.children)
        if (c != null && c is! bool) c,
    ];
    if (validChildren.isEmpty) return const SizedBox.shrink();

    final hasBackdrop = validChildren.any((c) => c is ScriptingVNode && _isFullBleedBackdrop(c));
    final allBackdrops = validChildren.every((c) => c is ScriptingVNode && _isFullBleedBackdrop(c));

    Widget buildStack(bool boundedW, bool boundedH) {
      final canExpand = boundedW && boundedH;
      final stackChildren = <Widget>[];
      var placedFirstUnpositioned = false;
      for (final c in validChildren) {
        final built = _renderChild(c, fg: fg);
        if (c is ScriptingVNode && _isFullBleedBackdrop(c)) {
          if (allBackdrops && !canExpand && !placedFirstUnpositioned) {
            placedFirstUnpositioned = true;
            stackChildren.add(
              ConstrainedBox(
                constraints: const BoxConstraints(minWidth: 1, minHeight: 1),
                child: built,
              ),
            );
          } else {
            stackChildren.add(Positioned.fill(child: built));
          }
        } else {
          stackChildren.add(built);
        }
      }
      return Stack(
        fit: canExpand ? StackFit.expand : StackFit.loose,
        alignment: alignment,
        children: stackChildren,
      );
    }

    if (!hasBackdrop) {
      return Stack(
        fit: StackFit.loose,
        alignment: alignment,
        children: [
          for (final c in validChildren) _renderChild(c, fg: fg),
        ],
      );
    }

    return LayoutBuilder(
      builder: (_, box) {
        final boundedW = box.hasBoundedWidth && box.maxWidth > 0;
        final boundedH = box.hasBoundedHeight && box.maxHeight > 0;
        if (boundedW && boundedH) {
          return SizedBox(
            width: box.maxWidth,
            height: box.maxHeight,
            child: buildStack(true, true),
          );
        }
        return buildStack(boundedW, boundedH);
      },
    );
  }

  Widget _buildGrid(BuildContext context, GrassBagTokens t, Color? fg) {
    final rawCols = props['columns'];
    int cols = 2;
    if (rawCols is num) {
      cols = rawCols.toInt().clamp(1, 4);
    } else if (rawCols is List && rawCols.isNotEmpty) {
      cols = rawCols.length.clamp(1, 4);
    }
    final gap = _asDouble(props['spacing']) ?? 10.0;
    final items = [
      for (final c in node.children)
        if (c != null && c is! bool) _renderChild(c, fg: fg),
    ];
    if (items.isEmpty) return const SizedBox.shrink();

    return LayoutBuilder(
      builder: (_, box) {
        final w = box.maxWidth.isFinite ? box.maxWidth : 360.0;
        final effCols = w < 300 ? 1 : (w < 460 ? math.min(cols, 2) : cols);
        final rows = <Widget>[];
        for (var i = 0; i < items.length; i += effCols) {
          if (i > 0) rows.add(SizedBox(height: gap));
          rows.add(
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var c = 0; c < effCols; c++) ...[
                  if (c > 0) SizedBox(width: gap),
                  Expanded(
                    child: (i + c < items.length) ? items[i + c] : const SizedBox.shrink(),
                  ),
                ],
              ],
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: rows,
        );
      },
    );
  }

  Widget _buildHorizontalGrid(BuildContext context, GrassBagTokens t, Color? fg) {
    final rawRows = props['rows'];
    int rowCount = 2;
    if (rawRows is num) {
      rowCount = rawRows.toInt().clamp(1, 4);
    } else if (rawRows is List && rawRows.isNotEmpty) {
      rowCount = rawRows.length.clamp(1, 4);
    }
    final gap = _asDouble(props['spacing']) ?? 10.0;
    final items = [
      for (final c in node.children)
        if (c != null && c is! bool) _renderChild(c, fg: fg),
    ];
    if (items.isEmpty) return const SizedBox.shrink();
    final cols = (items.length / rowCount).ceil();
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      physics: const BouncingScrollPhysics(),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var c = 0; c < cols; c++) ...[
            if (c > 0) SizedBox(width: gap),
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var r = 0; r < rowCount; r++) ...[
                  if (r > 0) SizedBox(height: gap),
                  if (c * rowCount + r < items.length) items[c * rowCount + r],
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildGeometryReader(BuildContext context, GrassBagTokens t, Color? fg) {
    final renderProp = props['children'] is ScriptingCallable
        ? props['children'] as ScriptingCallable
        : (node.children.isNotEmpty && node.children.first is ScriptingCallable
            ? node.children.first as ScriptingCallable
            : null);
    return LayoutBuilder(
      builder: (_, box) {
        final w = box.maxWidth.isFinite ? box.maxWidth : 360.0;
        final h = box.maxHeight.isFinite ? box.maxHeight : (_asDouble(props['height']) ?? 180.0);
        if (renderProp != null) {
          final geo = <String, Object?>{
            'size': <String, Object?>{'width': w, 'height': h},
            'width': w,
            'height': h,
          };
          final produced = renderProp.callSync([geo]);
          return _renderChild(produced, fg: fg);
        }
        return _buildVStack(context, t, spacing: 8, fg: fg);
      },
    );
  }

  Widget _buildGlassEffectContainer(BuildContext context, GrassBagTokens t, Color? fg) {
    final spacing = _asDouble(props['spacing']) ?? 10.0;
    final radius = _asDouble(props['cornerRadius']) ?? 22.0;
    final tint = GrassBagUiAdapter.resolveColor(props['tint'], t);
    final shellTheme = resolveMiniAppShellTheme(context, tier: tier);
    final effectiveTier = resolveMiniAppFloatingGlassTier(shellTheme, tier: tier);
    return GrassBagGlass(
      tier: effectiveTier,
      borderRadius: radius,
      clearGlass: true,
      interactiveGlow: true,
      tintColor: tint?.withValues(alpha: t.isDark ? 0.24 : 0.16),
      padding: _parseEdgeInsets(props['padding']) ?? const EdgeInsets.all(14),
      clipBehavior: Clip.antiAlias,
      child: _buildVStack(context, t, spacing: spacing, fg: fg),
    );
  }

  Widget _buildLabeledContent(BuildContext context, GrassBagTokens t, Color? fg) {
    final rawLabel = props['title'] ?? props['label'];
    final value = props['value']?.toString();
    final iconName = (props['systemImage'] ?? props['icon'])?.toString();
    final trailingChildren = [
      for (final c in node.children)
        if (c != null && c is! bool) _renderChild(c, fg: fg, inHorizontal: true),
    ];

    final Widget labelWidget = rawLabel is ScriptingVNode
        ? _renderChild(rawLabel, fg: fg, inHorizontal: true)
        : Text(
            (rawLabel ?? '').toString(),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 15, fontWeight: FontWeight.w400, color: fg ?? t.text),
          );

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 34),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            if (iconName != null && iconName.isNotEmpty) ...[
              Icon(
                GrassBagUiAdapter.resolveIcon(iconName),
                size: 18,
                color: GrassBagUiAdapter.resolveColor(props['tint'] ?? props['color'], t) ?? t.primary,
              ),
              const SizedBox(width: 9),
            ],
            Expanded(child: labelWidget),
            const SizedBox(width: 10),
            if (trailingChildren.isNotEmpty)
              Flexible(
                flex: 0,
                child: Row(mainAxisSize: MainAxisSize.min, children: trailingChildren),
              )
            else if (value != null)
              Text(
                value,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w400,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: t.text2,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildScrollView(BuildContext context, GrassBagTokens t, Color? fg) {
    final axes = (props['axes'] ?? props['axis'] ?? 'vertical').toString().toLowerCase();
    final isHorizontal = axes.contains('horizontal') || axes == 'x';
    final refreshCb = _callbackProp(['refreshable', 'onRefresh']);
    final searchCfg = suppressSearchable ? null : props['searchable'];

    if (isHorizontal) {
      final scroll = SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
        padding: const EdgeInsets.symmetric(vertical: 2),
        physics: const BouncingScrollPhysics(),
        child: _buildHStack(context, t, fg: fg, unboundedWidth: true),
      );
      bool containsGlassControl(List<Object?> kids, {int depth = 2}) {
        if (depth < 0) return false;
        for (final k in kids) {
          if (k is! ScriptingVNode) continue;
          if (k.tag == 'Chip' ||
              k.tag == 'Chips' ||
              k.tag == 'GlassEffectContainer' ||
              k.props['glassEffect'] != null ||
              (k.tag == 'Button' &&
                  (k.props['buttonStyle']?.toString().toLowerCase().contains('glass') ?? false))) {
            return true;
          }
          if (containsGlassControl(k.children, depth: depth - 1)) return true;
        }
        return false;
      }
      // Avoid wrapping hardware Kyant Liquid Glass backdrop filters inside a
      // ShaderMask offscreen saveLayer subpass (which clips/shifts BackdropFilter
      // coordinates on Impeller Vulkan).
      if (props['edgeFade'] == false ||
          props['fadeEdges'] == false ||
          (GrassBagGlassConfig.useKyantLiquidEngine &&
              containsGlassControl(node.children))) {
        return scroll;
      }
      return GrassBagEdgeFadeMask(
        fadeStart: _asBool(props['fadeStart']),
        fadeEnd: _asBool(props['fadeEnd'], fallback: true),
        fadeWidth: _asDouble(props['fadeWidth']) ?? 24.0,
        child: scroll,
      );
    }
    final maxH = _asDouble(props['height']);
    final validKids = [
      for (final c in node.children)
        if (c != null && c is! bool) c,
    ];
    final singleConstrainedChild = validKids.length == 1 &&
        validKids.first is ScriptingVNode &&
        (validKids.first as ScriptingVNode).props['frame'] is Map &&
        _asDouble(((validKids.first as ScriptingVNode).props['frame'] as Map)['maxWidth']) != null &&
        _asDouble(((validKids.first as ScriptingVNode).props['frame'] as Map)['maxWidth'])!.isFinite;
    final body = singleConstrainedChild
        ? Align(
            alignment: Alignment.topCenter,
            child: _renderChild(validKids.first, fg: fg),
          )
        : _buildVStack(context, t, spacing: _asDouble(props['spacing']) ?? 10, fg: fg);
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (searchCfg is Map)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: GbMiniAppAvoidanceRegion(
              weight: 2.4,
              label: 'scroll_search',
              child: _buildSearchBarFromConfig(context, searchCfg),
            ),
          ),
        body,
      ],
    );
    Widget buildCupertinoScroll(Widget sliverBody) {
      return CustomScrollView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
        slivers: [
          if (refreshCb != null)
            CupertinoSliverRefreshControl(
              onRefresh: () async {
                HapticFeedback.lightImpact();
                await engine.invokeCallback(refreshCb);
              },
            ),
          SliverToBoxAdapter(child: sliverBody),
        ],
      );
    }

    if (maxH != null && maxH > 40) {
      return SizedBox(
        height: maxH,
        child: buildCupertinoScroll(content),
      );
    }
    return LayoutBuilder(
      builder: (ctx, box) {
        if (box.hasBoundedHeight) {
          return buildCupertinoScroll(
            ConstrainedBox(
              constraints: BoxConstraints(minHeight: box.maxHeight),
              child: content,
            ),
          );
        }
        if (refreshCb != null) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Align(
                alignment: Alignment.centerRight,
                child: GrassBagSecondaryGlassButton(
                  label: '刷新',
                  icon: CupertinoIcons.refresh,
                  height: 30,
                  tier: tier,
                  onTap: () => _fire(refreshCb),
                ),
              ),
              const SizedBox(height: 8),
              content,
            ],
          );
        }
        return content;
      },
    );
  }

  double _rowSeparatorIndent(Object? raw) {
    if (raw is ScriptingVNode) {
      if (raw.tag == 'Label') return 44.0;
      if ((raw.tag == 'NavigationLink' ||
              raw.tag == 'Button' ||
              raw.tag == 'Toggle' ||
              raw.tag == 'DisclosureGroup') &&
          (raw.props['systemImage'] != null || raw.props['icon'] != null)) {
        return 44.0;
      }
      if (raw.tag == 'HStack') {
        for (final c in raw.children) {
          if (c == null || c is bool) continue;
          if (c is ScriptingVNode && (c.tag == 'Image' || c.tag == 'Avatar')) {
            return 52.0;
          }
          break;
        }
      }
    }
    return 16.0;
  }

  Widget _buildListRowContent(
    Widget child, {
    double horizontalPadding = 16.0,
  }) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 44.0),
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: horizontalPadding,
          vertical: 10.0,
        ),
        child: Align(
          alignment: Alignment.centerLeft,
          child: child,
        ),
      ),
    );
  }

  Widget _buildListOrForm(BuildContext context, GrassBagTokens t, Color? fg) {
    final listStyle = ScriptingListStyle.parse(props['listStyle']);
    final isPlain = listStyle == ScriptingListStyle.plain;
    final isGrouped = listStyle == ScriptingListStyle.grouped;
    final isInset = listStyle == ScriptingListStyle.inset;
    final isGroupedBg = listStyle == ScriptingListStyle.insetGrouped ||
        isGrouped ||
        listStyle == ScriptingListStyle.sidebar;
    final hideSep = (props['listRowSeparator'] ?? '').toString().toLowerCase() == 'hidden';
    final sepTint = GrassBagUiAdapter.resolveColor(props['listRowSeparatorTint'], t) ?? t.sep;
    final searchCfg = suppressSearchable ? null : props['searchable'];
    final refreshCb = _callbackProp(['refreshable', 'onRefresh']);
    final iosStyle = GrassBagIos27Style.of(context);
    final shellTheme = resolveMiniAppShellTheme(context, tier: tier);
    final useGlassCards = tier != GrassBagGlassTier.solid &&
        shellTheme.surface.useBackdropBlur &&
        !iosStyle.highContrast &&
        !iosStyle.reduceTransparency &&
        shellTheme.surfaceStyle != MiniAppSurfaceStyle.solid;
    final cardRadius = iosStyle.scaleRadius(
      listStyle == ScriptingListStyle.sidebar ? 12.0 : 14.0,
    );

    // Flatten top-level Fragment & static ForEach children so SliverList.builder
    // virtualizes every row lazily without eagerly building off-screen widgets.
    final flatItems = <Object>[];
    void collectItems(List<Object?> source) {
      for (final c in source) {
        if (c == null || c is bool) continue;
        if (c is ScriptingVNode && c.isFragment) {
          collectItems(c.children);
        } else if (c is ScriptingVNode &&
            c.tag == 'ForEach' &&
            c.props['data'] == null &&
            c.props['count'] == null) {
          collectItems(c.children);
        } else {
          flatItems.add(c);
        }
      }
    }

    collectItems(node.children);

    bool isSectionLike(Object item) =>
        item is ScriptingVNode &&
        (item.tag == 'Section' ||
            item.tag == 'Card' ||
            item.tag == 'HeroCard' ||
            item.tag == 'GroupBox' ||
            item.tag == 'DisclosureGroup');

    // Precompute lightweight virtualized descriptors (zero widget creation yet).
    final entries = <({
      Object raw,
      bool isBlock,
      bool isFirstInGroup,
      bool isLastInGroup,
      bool addTopGap,
    })>[];

    for (var i = 0; i < flatItems.length; i++) {
      final item = flatItems[i];
      final block = isSectionLike(item);
      if (block) {
        entries.add((
          raw: item,
          isBlock: true,
          isFirstInGroup: true,
          isLastInGroup: true,
          addTopGap: i > 0,
        ));
      } else {
        final prevIsLoose = i > 0 && !isSectionLike(flatItems[i - 1]);
        final nextIsLoose = i + 1 < flatItems.length && !isSectionLike(flatItems[i + 1]);
        entries.add((
          raw: item,
          isBlock: false,
          isFirstInGroup: !prevIsLoose,
          isLastInGroup: !nextIsLoose,
          addTopGap: i > 0 && !prevIsLoose,
        ));
      }
    }

    Widget buildEntry(BuildContext ctx, int index) {
      final entry = entries[index];
      if (entry.isBlock) {
        final rendered = _renderChild(entry.raw, fg: fg);
        if (!entry.addTopGap) return rendered;
        return Padding(
          padding: EdgeInsets.only(top: isPlain ? 8.0 : 18.0),
          child: rendered,
        );
      }

      final rowWidget = GbGroupedCardScope(
        insideGroupedCard: !isPlain && !isInset,
        child: _buildListRowContent(
          _renderChild(entry.raw, fg: fg),
          horizontalPadding: isInset ? 0.0 : 16.0,
        ),
      );
      final indent = _rowSeparatorIndent(entry.raw);
      final showTopSep = !entry.isFirstInGroup && !hideSep;

      Widget rowWithSep = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showTopSep)
            Divider(
              height: 0.5,
              thickness: 0.5,
              indent: isInset ? 0.0 : indent,
              color: sepTint,
            ),
          rowWidget,
        ],
      );

      if (isPlain || isInset) {
        if (!entry.addTopGap) return rowWithSep;
        return Padding(
          padding: const EdgeInsets.only(top: 8.0),
          child: rowWithSep,
        );
      }

      if (isGrouped) {
        rowWithSep = DecoratedBox(
          decoration: BoxDecoration(
            color: t.cardSolid,
            border: Border(
              top: entry.isFirstInGroup
                  ? BorderSide(color: t.sep, width: 0.5)
                  : BorderSide.none,
              bottom: entry.isLastInGroup
                  ? BorderSide(color: t.sep, width: 0.5)
                  : BorderSide.none,
            ),
          ),
          child: rowWithSep,
        );
      } else {
        // insetGrouped / sidebar: seamless rounded corners across virtualized rows
        final radius = BorderRadius.vertical(
          top: entry.isFirstInGroup ? Radius.circular(cardRadius) : Radius.zero,
          bottom: entry.isLastInGroup ? Radius.circular(cardRadius) : Radius.zero,
        );
        final cardColor = useGlassCards
            ? t.card.withValues(alpha: t.isDark ? 0.82 : 0.90)
            : t.cardSolid;
        rowWithSep = DecoratedBox(
          decoration: ShapeDecoration(
            color: cardColor,
            shape: RoundedSuperellipseBorder(borderRadius: radius),
          ),
          child: ClipRSuperellipse(
            borderRadius: radius,
            child: rowWithSep,
          ),
        );
      }

      if (!entry.addTopGap) return rowWithSep;
      return Padding(
        padding: const EdgeInsets.only(top: 18.0),
        child: rowWithSep,
      );
    }

    Widget wrapScope(Widget child) => ScriptingListStyleScope(
          style: listStyle,
          insideList: true,
          child: child,
        );

    return wrapScope(
      LayoutBuilder(
        builder: (ctx, box) {
          if (!box.hasBoundedHeight) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (searchCfg is Map)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: GbMiniAppAvoidanceRegion(
                      weight: 2.4,
                      label: 'list_search',
                      child: _buildSearchBarFromConfig(ctx, searchCfg),
                    ),
                  ),
                if (refreshCb != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Align(
                      alignment: Alignment.centerRight,
                      child: GrassBagSecondaryGlassButton(
                        label: '刷新',
                        icon: CupertinoIcons.refresh,
                        height: 30,
                        tier: tier,
                        onTap: () => _fire(refreshCb),
                      ),
                    ),
                  ),
                for (var i = 0; i < entries.length; i++) buildEntry(ctx, i),
              ],
            );
          }

          final botPad = MediaQuery.paddingOf(ctx).bottom;
          final isWide = box.maxWidth >= 760.0;
          final hPad = (isGrouped || isPlain)
              ? 0.0
              : (listStyle == ScriptingListStyle.sidebar ? 12.0 : 16.0);

          Widget constrainWide(Widget w) {
            if (!isWide) return w;
            return Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 740.0),
                child: w,
              ),
            );
          }

          final scrollView = CustomScrollView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            physics: const BouncingScrollPhysics(
              parent: AlwaysScrollableScrollPhysics(),
            ),
            slivers: [
              if (refreshCb != null)
                CupertinoSliverRefreshControl(
                  onRefresh: () async {
                    HapticFeedback.lightImpact();
                    await engine.invokeCallback(refreshCb);
                  },
                ),
              if (searchCfg is Map)
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(
                    hPad == 0.0 ? 16.0 : hPad,
                    10,
                    hPad == 0.0 ? 16.0 : hPad,
                    8,
                  ),
                  sliver: SliverToBoxAdapter(
                    child: constrainWide(
                      GbMiniAppAvoidanceRegion(
                        weight: 2.4,
                        label: 'list_search',
                        child: _buildSearchBarFromConfig(ctx, searchCfg),
                      ),
                    ),
                  ),
                ),
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  hPad,
                  searchCfg is Map ? 4 : 10,
                  hPad,
                  56 + botPad,
                ),
                sliver: SliverList.builder(
                  itemCount: entries.length,
                  itemBuilder: (itemCtx, idx) =>
                      constrainWide(buildEntry(itemCtx, idx)),
                ),
              ),
            ],
          );

          if (!isGroupedBg) return scrollView;
          return ColoredBox(color: t.bgGrouped, child: scrollView);
        },
      ),
    );
  }

  Widget _buildSectionOrCard(
    BuildContext context,
    GrassBagTokens t,
    GbUiRenderBackend backend,
    Color? fg,
  ) {
    final iosStyle = GrassBagIos27Style.of(context);
    final listScope = ScriptingListStyleScope.maybeOf(context);
    final isSectionInList = node.tag == 'Section' && listScope != null;
    final activeListStyle = listScope?.style ?? ScriptingListStyle.insetGrouped;
    final isPlainSection = isSectionInList &&
        (activeListStyle == ScriptingListStyle.plain ||
            activeListStyle == ScriptingListStyle.inset);
    final isGroupedEdgeSection =
        isSectionInList && activeListStyle == ScriptingListStyle.grouped;

    final header = props['header'] ?? props['title'];
    final footer = props['footer'] ?? props['subtitle'];
    final hideSep = (props['listRowSeparator'] ?? '').toString().toLowerCase() == 'hidden';
    final sepTint = GrassBagUiAdapter.resolveColor(props['listRowSeparatorTint'], t) ?? iosStyle.border;
    final validRaw = [
      for (final c in node.children)
        if (c != null && c is! bool) c,
    ];
    final singleDisclosure = validRaw.length == 1 &&
        validRaw.first is ScriptingVNode &&
        (validRaw.first as ScriptingVNode).tag == 'DisclosureGroup';
    final children = <Widget>[
      for (final c in validRaw) _renderChild(c, fg: fg),
    ];

    final explicitSurface = MiniAppSurfaceStyle.parseOrNull(props['surfaceStyle']);
    final shellTheme = resolveMiniAppShellTheme(context, tier: tier);
    final useRealGlassCard = explicitSurface == MiniAppSurfaceStyle.liquidGlass ||
        explicitSurface == MiniAppSurfaceStyle.frosted;
    final allowNaturalGlass = tier != GrassBagGlassTier.solid &&
        shellTheme.surface.useBackdropBlur &&
        !iosStyle.highContrast &&
        !iosStyle.reduceTransparency &&
        shellTheme.surfaceStyle != MiniAppSurfaceStyle.solid;
    final cardRadius = iosStyle.scaleRadius(
      _asDouble(props['cornerRadius']) ??
          (node.tag == 'Section' ? 14.0 : 20.0),
    );

    final rowHPad =
        (isSectionInList && activeListStyle == ScriptingListStyle.inset) ? 0.0 : 16.0;

    final cardInner = GbGroupedCardScope(
      insideGroupedCard: !isPlainSection,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0 && !hideSep)
              Divider(
                height: iosStyle.borderWidth,
                thickness: iosStyle.borderWidth,
                indent: rowHPad == 0.0 ? 0.0 : _rowSeparatorIndent(validRaw[i]),
                color: sepTint,
              ),
            _buildListRowContent(
              children[i],
              horizontalPadding: rowHPad,
            ),
          ],
        ],
      ),
    );

    Widget buildBody() {
      if (singleDisclosure) return children.first;
      if (useRealGlassCard) {
        return GrassBagGlass(
          tier: resolveMiniAppFloatingGlassTier(shellTheme, tier: tier),
          borderRadius: cardRadius,
          useCardQuality: true,
          clearGlass: explicitSurface == MiniAppSurfaceStyle.liquidGlass,
          clipBehavior: Clip.antiAlias,
          child: cardInner,
        );
      }
      // SwiftUI `List(listStyle="plain")` / `inset`: NO card border/frame!
      if (isPlainSection) {
        return cardInner;
      }
      if (isGroupedEdgeSection) {
        return DecoratedBox(
          decoration: BoxDecoration(
            color: t.cardSolid,
            border: Border.symmetric(
              horizontal: BorderSide(color: t.sep, width: 0.5),
            ),
          ),
          child: cardInner,
        );
      }
      if (allowNaturalGlass) {
        return GrassBagNeutralGlassCard(
          borderRadius: cardRadius,
          padding: EdgeInsets.zero,
          child: cardInner,
        );
      }
      // Authentic Apple `secondarySystemGroupedBackground` grouped card
      return DecoratedBox(
        decoration: ShapeDecoration(
          color: t.cardSolid,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(cardRadius),
          ),
        ),
        child: ClipRSuperellipse(
          borderRadius: BorderRadius.circular(cardRadius),
          child: cardInner,
        ),
      );
    }

    // Apple HIG Section Header: 13pt Regular UPPERCASE inside insetGrouped/grouped List/Form
    final headerText = header is ScriptingVNode ? null : header?.toString();
    final shouldUppercaseHeader = isSectionInList &&
        (activeListStyle == ScriptingListStyle.insetGrouped ||
            activeListStyle == ScriptingListStyle.grouped);
    final formattedHeader = headerText != null && shouldUppercaseHeader
        ? headerText.toUpperCase()
        : headerText;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (header != null)
          Padding(
            padding: EdgeInsets.fromLTRB(
              rowHPad == 0.0 ? 0.0 : 16.0,
              isPlainSection ? 10.0 : 4.0,
              rowHPad == 0.0 ? 0.0 : 16.0,
              7.0,
            ),
            child: header is ScriptingVNode
                ? _renderChild(header, fg: t.text2)
                : Text(
                    formattedHeader ?? '',
                    style: TextStyle(
                      fontSize: 13.0,
                      fontWeight: FontWeight.w400,
                      letterSpacing: -0.08,
                      height: 18.0 / 13.0,
                      color: t.text2,
                    ),
                  ),
          ),
        buildBody(),
        if (footer != null)
          Padding(
            padding: EdgeInsets.fromLTRB(
              rowHPad == 0.0 ? 0.0 : 16.0,
              7.0,
              rowHPad == 0.0 ? 0.0 : 16.0,
              isPlainSection ? 8.0 : 0.0,
            ),
            child: footer is ScriptingVNode
                ? _renderChild(footer, fg: t.text2)
                : Text(
                    footer.toString(),
                    style: TextStyle(
                      fontSize: 13.0,
                      fontWeight: FontWeight.w400,
                      letterSpacing: -0.08,
                      height: 18.0 / 13.0,
                      color: t.text2,
                    ),
                  ),
          ),
      ],
    );
  }

  Widget _buildDisclosureGroup(
    BuildContext context,
    GrassBagTokens t,
    GbUiRenderBackend backend,
    Color? fg,
  ) {
    final rawLabel = props['label'] ?? props['title'];
    final Widget? customLabel = rawLabel is ScriptingVNode
        ? _renderChild(rawLabel, fg: fg, inHorizontal: true)
        : null;
    final title = rawLabel is ScriptingVNode
        ? _collectText([rawLabel]).trim()
        : (rawLabel ?? '展开详情').toString();
    final subtitle = props['subtitle']?.toString();
    final iconName = (props['systemImage'] ?? props['icon'])?.toString();
    final rawExp = props['isExpanded'] ?? props['expanded'];
    final isControlled = rawExp != null;
    final expanded = _unwrapBoolProp(rawExp);
    final onChanged = _callbackProp(['onChanged', 'onChange']);
    final expObs = rawExp is Map && rawExp['__gb_observable__'] is ScriptingObservable
        ? rawExp['__gb_observable__'] as ScriptingObservable
        : null;

    return GbDisclosureGroup(
      title: title.isNotEmpty ? title : '展开详情',
      labelWidget: customLabel,
      subtitle: subtitle,
      icon: iconName != null ? GrassBagUiAdapter.resolveIcon(iconName) : null,
      initiallyExpanded: expanded,
      expanded: isControlled ? expanded : null,
      onExpandedChanged: (next) {
        if (expObs != null) {
          expObs.setValue(next);
        }
        if (onChanged != null) {
          _fire(onChanged, [next]);
        }
      },
      child: _buildVStack(context, t, spacing: 8, fg: fg),
    );
  }

  // ---------------------------------------------------------------------------
  // Typography, Media & Rich Widgets
  // ---------------------------------------------------------------------------

  Widget _buildText(BuildContext context, GrassBagTokens t, Color? fg) {
    if (props['timerInterval'] != null || props['targetDate'] != null) {
      return _buildTimerText(context, t, GrassBagUiAdapter.of(context), fg);
    }
    var text = _collectText(node.children);
    final textCase = props['textCase']?.toString().trim().toLowerCase();
    if (textCase == 'uppercase') {
      text = text.toUpperCase();
    } else if (textCase == 'lowercase') {
      text = text.toLowerCase();
    }
    final style = _resolveTextStyle(t, fg);
    final limit = (props['lineLimit'] as num?)?.toInt();
    final alignStr = (props['multilineTextAlignment'] ?? props['textAlign'] ?? '')
        .toString()
        .toLowerCase();
    final textAlign = switch (alignStr) {
      'center' => TextAlign.center,
      'trailing' || 'right' => TextAlign.right,
      _ => TextAlign.left,
    };
    return Text(
      text,
      maxLines: limit,
      overflow: limit != null ? TextOverflow.ellipsis : TextOverflow.visible,
      textAlign: textAlign,
      style: style,
    );
  }

  Widget _buildTimerText(
    BuildContext context,
    GrassBagTokens t,
    GbUiRenderBackend backend,
    Color? fg,
  ) {
    DateTime target = DateTime.now().add(const Duration(minutes: 5));
    var mode = (props['mode'] ?? 'countdown').toString().toLowerCase();
    final interval = props['timerInterval'];
    final rawTarget = props['targetDate'] ?? (interval is Map ? (interval['end'] ?? interval['target']) : interval);
    if (rawTarget is num) {
      target = DateTime.fromMillisecondsSinceEpoch(rawTarget.toInt());
    } else if (rawTarget is Map && rawTarget['__gb_date__'] is DateTime) {
      target = rawTarget['__gb_date__'] as DateTime;
    } else if (rawTarget is String && rawTarget.trim().isNotEmpty) {
      target = DateTime.tryParse(rawTarget.trim()) ?? target;
    }
    if (props['countsDown'] == false) mode = 'countup';
    final onComplete = _callbackProp(['onComplete', 'onFinish']);
    return backend.buildTimerText(
      context,
      targetDate: target,
      mode: mode,
      style: _resolveTextStyle(t, fg),
      onComplete: onComplete != null ? () => _fire(onComplete) : null,
    );
  }

  static ({double size, FontWeight weight, double lineHeight, double tracking})?
      _resolveDynamicTypeSpec(String rawName) {
    return switch (rawName.trim().toLowerCase()) {
      'largetitle' => (
          size: 34.0,
          weight: FontWeight.w400,
          lineHeight: 41.0,
          tracking: 0.37,
        ),
      'title' => (
          size: 28.0,
          weight: FontWeight.w400,
          lineHeight: 34.0,
          tracking: 0.36,
        ),
      'title2' => (
          size: 22.0,
          weight: FontWeight.w400,
          lineHeight: 28.0,
          tracking: 0.35,
        ),
      'title3' => (
          size: 20.0,
          weight: FontWeight.w400,
          lineHeight: 25.0,
          tracking: 0.38,
        ),
      'headline' => (
          size: 17.0,
          weight: FontWeight.w600,
          lineHeight: 22.0,
          tracking: -0.41,
        ),
      'body' => (
          size: 17.0,
          weight: FontWeight.w400,
          lineHeight: 22.0,
          tracking: -0.41,
        ),
      'callout' => (
          size: 16.0,
          weight: FontWeight.w400,
          lineHeight: 21.0,
          tracking: -0.32,
        ),
      'subheadline' => (
          size: 15.0,
          weight: FontWeight.w400,
          lineHeight: 20.0,
          tracking: -0.24,
        ),
      'footnote' => (
          size: 13.0,
          weight: FontWeight.w400,
          lineHeight: 18.0,
          tracking: -0.08,
        ),
      'caption' => (
          size: 12.0,
          weight: FontWeight.w400,
          lineHeight: 16.0,
          tracking: 0.0,
        ),
      'caption2' => (
          size: 11.0,
          weight: FontWeight.w400,
          lineHeight: 13.0,
          tracking: 0.07,
        ),
      _ => null,
    };
  }

  TextStyle _resolveTextStyle(GrassBagTokens t, Color? fg) {
    // Apple HIG Dynamic Type default: `body` = 17pt Regular, 22pt lineHeight, -0.41 tracking.
    double size = 17.0;
    FontWeight weight = FontWeight.w400;
    double? lineHeight = 22.0;
    double? tracking = -0.41;
    String? fontFamily;
    List<String>? fallbackFamilies;

    void applyDesign(String? rawDesign) {
      final d = rawDesign?.trim().toLowerCase();
      switch (d) {
        case 'monospaced' || 'mono':
          fontFamily = 'SF Mono';
          fallbackFamilies = const ['Menlo', 'monospace'];
        case 'rounded':
          fontFamily = 'SF Pro Rounded';
          fallbackFamilies = const ['UI-Rounded', 'SFPro', 'HiraginoSansGB', 'sans-serif'];
        case 'serif':
          fontFamily = 'New York';
          fallbackFamilies = const ['Georgia', 'Times New Roman', 'serif'];
      }
    }

    final rawFont = props['font'];
    if (rawFont is num) {
      size = rawFont.toDouble();
      lineHeight = null;
      tracking = null;
    } else if (rawFont is String) {
      final spec = _resolveDynamicTypeSpec(rawFont);
      if (spec != null) {
        size = spec.size;
        weight = spec.weight;
        lineHeight = spec.lineHeight;
        tracking = spec.tracking;
      } else {
        final lower = rawFont.trim().toLowerCase();
        if (lower == 'monospaced' || lower == 'mono' || lower == 'rounded' || lower == 'serif') {
          applyDesign(lower);
        } else {
          final parsedSize = double.tryParse(lower);
          if (parsedSize != null && parsedSize > 0) {
            size = parsedSize;
            lineHeight = null;
            tracking = null;
          }
        }
      }
    } else if (rawFont is Map) {
      final styleName = (rawFont['style'] ?? rawFont['textStyle'] ?? rawFont['name'])?.toString();
      if (styleName != null) {
        final spec = _resolveDynamicTypeSpec(styleName);
        if (spec != null) {
          size = spec.size;
          weight = spec.weight;
          lineHeight = spec.lineHeight;
          tracking = spec.tracking;
        }
      }
      final mapSize = _asDouble(rawFont['size']);
      if (mapSize != null && mapSize > 0) {
        size = mapSize;
        lineHeight = null;
        tracking = null;
      }
      if (rawFont['weight'] != null) {
        weight = _parseFontWeight(rawFont['weight'].toString(), weight);
      }
      applyDesign(rawFont['design']?.toString());
      final customFamily = rawFont['family']?.toString() ?? rawFont['fontFamily']?.toString();
      if (customFamily != null && customFamily.trim().isNotEmpty && fontFamily == null) {
        fontFamily = customFamily.trim();
      }
    }

    applyDesign(props['fontDesign']?.toString());

    if (props['fontWeight'] != null) {
      weight = _parseFontWeight(props['fontWeight'].toString(), weight);
    }
    if (_asBool(props['bold'])) weight = FontWeight.w700;
    if (_asBool(props['monospaced'])) {
      applyDesign('monospaced');
    }

    final customTracking = _asDouble(props['tracking'] ?? props['kerning']);
    final lineSpacing = _asDouble(props['lineSpacing']);
    final tabular = _asBool(props['monospacedDigit']);
    final effectiveHeight = lineSpacing != null
        ? (1.0 + lineSpacing / math.max(10.0, size))
        : (lineHeight != null ? (lineHeight / math.max(1.0, size)) : (22.0 / 17.0));

    return TextStyle(
      fontSize: size,
      fontWeight: weight,
      letterSpacing: customTracking ?? tracking,
      fontStyle: _asBool(props['italic']) ? FontStyle.italic : FontStyle.normal,
      decoration: _asBool(props['strikethrough'])
          ? TextDecoration.lineThrough
          : (_asBool(props['underline']) ? TextDecoration.underline : TextDecoration.none),
      fontFamily: fontFamily,
      fontFamilyFallback: fallbackFamilies,
      fontFeatures: tabular ? const [FontFeature.tabularFigures()] : null,
      height: effectiveHeight,
      color: fg ?? t.text,
    );
  }

  FontWeight _parseFontWeight(String raw, FontWeight fallback) {
    return switch (raw.trim().toLowerCase()) {
      'ultralight' || '100' => FontWeight.w100,
      'thin' || '200' => FontWeight.w200,
      'light' || '300' => FontWeight.w300,
      'regular' || 'normal' || '400' => FontWeight.w400,
      'medium' || '500' => FontWeight.w500,
      'semibold' || '600' => FontWeight.w600,
      'bold' || '700' => FontWeight.w700,
      'heavy' || '800' => FontWeight.w800,
      'black' || '900' => FontWeight.w900,
      _ => fallback,
    };
  }

  Widget _buildLabel(BuildContext context, GrassBagTokens t, Color? fg) {
    final title = (props['title'] ?? _collectText(node.children)).toString();
    final sysImg = (props['systemImage'] ?? props['icon'] ?? 'sparkles').toString();
    final color = fg ??
        GrassBagUiAdapter.resolveColor(props['tint'] ?? props['color'], t) ??
        t.text;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(GrassBagUiAdapter.resolveIcon(sysImg), size: 17, color: color),
        const SizedBox(width: 7),
        Flexible(
          child: Text(
            title,
            style: _resolveTextStyle(t, color),
          ),
        ),
      ],
    );
  }

  Widget _buildImage(BuildContext context, GrassBagTokens t, Color? fg) {
    final uiImageObj = props['image'] is Map && (props['image'] as Map)['__gb_uiimage__'] == true
        ? props['image'] as Map
        : null;

    final sysName = (props['systemName'] ??
            props['systemImage'] ??
            uiImageObj?['systemName'])
        ?.toString();
    if (sysName != null && sysName.trim().isNotEmpty) {
      double? fontSz;
      final rawFont = props['font'];
      if (rawFont is num) {
        fontSz = rawFont.toDouble();
      } else if (rawFont is String) {
        fontSz = switch (rawFont.trim().toLowerCase()) {
          'largetitle' => 34.0,
          'title' => 28.0,
          'title2' => 22.0,
          'title3' => 20.0,
          'headline' => 17.0,
          'body' => 17.0,
          'callout' => 16.0,
          'subheadline' => 15.0,
          'footnote' => 13.0,
          'caption' => 12.0,
          'caption2' => 11.0,
          _ => double.tryParse(rawFont.trim()),
        };
      } else if (rawFont is Map) {
        fontSz = _asDouble(rawFont['size']);
      }
      final scaleRaw = props['imageScale']?.toString().trim().toLowerCase();
      final scaleSz = switch (scaleRaw) {
        'small' => 14.0,
        'medium' => 18.0,
        'large' => 24.0,
        _ => null,
      };
      final sz = _asDouble(props['size']) ?? fontSz ?? scaleSz ?? 20.0;
      return Icon(
        GrassBagUiAdapter.resolveIcon(sysName),
        size: sz,
        color: fg ?? GrassBagUiAdapter.resolveColor(props['tint'], t) ?? t.primary,
      );
    }

    final fitMode = (props['contentMode'] ?? '').toString().toLowerCase();
    final fit = (_asBool(props['scaledToFit']) || _asBool(props['scaleToFit']) || fitMode == 'fit')
        ? BoxFit.contain
        : BoxFit.cover;
    final frameMap = props['frame'] is Map ? props['frame'] as Map : null;
    final w = _asDouble(props['width']) ?? _asDouble(frameMap?['width']);
    final h = _asDouble(props['height']) ?? _asDouble(frameMap?['height']) ?? 160.0;
    final radius = _asDouble(props['cornerRadius']) ?? 0.0;

    final rawBase64 = (props['base64'] ?? uiImageObj?['base64'])?.toString().trim() ?? '';
    final url = (props['imageUrl'] ?? props['url'] ?? props['src'] ?? '').toString().trim();
    final filePath = (props['filePath'] ?? props['path'] ?? uiImageObj?['filePath'] ?? '')
        .toString()
        .trim();

    Widget wrapMemImage(Uint8List bytes) => ClipRRect(
          borderRadius: BorderRadius.circular(radius),
          child: Image.memory(
            bytes,
            width: w,
            height: h,
            fit: fit,
            errorBuilder: (_, __, ___) => _imageFallbackBox(t, w, h),
          ),
        );

    String? b64Payload;
    if (rawBase64.isNotEmpty) {
      b64Payload = rawBase64.contains(',') ? rawBase64.split(',').last : rawBase64;
    } else if (url.startsWith('data:image/') && url.contains(';base64,')) {
      b64Payload = url.split(';base64,').last;
    }
    if (b64Payload != null && b64Payload.isNotEmpty) {
      try {
        return wrapMemImage(base64Decode(b64Payload.trim()));
      } catch (_) {
        return _imageFallbackBox(t, w, h);
      }
    }

    // Check local sandbox / bundled package assets (`filePath` or relative `url`)
    final localRef = filePath.isNotEmpty
        ? filePath
        : ((!url.startsWith('http://') && !url.startsWith('https://')) ? url : '');
    if (localRef.isNotEmpty) {
      final norm = localRef.replaceAll('\\', '/');
      for (final entry in engine.files.entries) {
        if (norm == entry.key ||
            norm == './${entry.key}' ||
            norm.endsWith('/${entry.key}')) {
          final val = entry.value;
          if (val.startsWith('data:') && val.contains(';base64,')) {
            try {
              final b64 = val.substring(val.indexOf(';base64,') + 8);
              return wrapMemImage(base64Decode(b64.trim()));
            } catch (_) {}
          }
        }
      }
      final sandboxRoot = engine.sandboxRoot;
      final appId = engine.packageId;
      final canReadSandboxDisk = !engine.restrictedPreview &&
          sandboxRoot != null &&
          sandboxRoot.isNotEmpty &&
          appId != null &&
          appId.isNotEmpty &&
          GbMiniAppPermissionManager.instance.isEffectiveGranted(
            appId,
            GbMiniAppPermission.files,
          );
      if (canReadSandboxDisk) {
        final diskBytes = miniAppReadLocalFileBytesSync(
          localRef,
          sandboxRoot: sandboxRoot,
        );
        if (diskBytes != null && diskBytes.isNotEmpty) {
          return wrapMemImage(diskBytes);
        }
      }
    }

    if (url.startsWith('http://') || url.startsWith('https://')) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: Image.network(
          url,
          width: w,
          height: h,
          fit: fit,
          loadingBuilder: (_, child, progress) {
            if (progress == null) return child;
            return Container(
              width: w ?? double.infinity,
              height: h,
              color: t.fill2,
              alignment: Alignment.center,
              child: GrassBagActivityIndicator(color: t.text3),
            );
          },
          errorBuilder: (_, __, ___) => _imageFallbackBox(t, w, h),
        ),
      );
    }
    return Icon(CupertinoIcons.photo, size: 22, color: fg ?? t.text3);
  }

  Widget _imageFallbackBox(GrassBagTokens t, double? w, double h) => Container(
        width: w ?? double.infinity,
        height: h,
        color: t.fill2,
        alignment: Alignment.center,
        child: Icon(CupertinoIcons.photo, color: t.text3),
      );

  Widget _buildColorView(BuildContext context, GrassBagTokens t, Color? fg) {
    final c = GrassBagUiAdapter.resolveColor(props['color'] ?? props['value'] ?? props['fill'], t) ??
        fg ??
        t.primary;
    final w = _asDouble(props['width']);
    final h = _asDouble(props['height']);
    final radius = _asDouble(props['cornerRadius']) ?? 0.0;
    if (w != null || h != null) {
      return Container(
        width: w,
        height: h,
        decoration: BoxDecoration(
          color: c,
          borderRadius: radius > 0 ? BorderRadius.circular(radius) : null,
        ),
      );
    }
    return LayoutBuilder(
      builder: (_, box) => Container(
        width: box.hasBoundedWidth ? box.maxWidth : 36.0,
        height: box.hasBoundedHeight ? box.maxHeight : 36.0,
        decoration: BoxDecoration(
          color: c,
          borderRadius: radius > 0 ? BorderRadius.circular(radius) : null,
        ),
      ),
    );
  }

  Widget _buildGradientView(
    BuildContext context,
    GrassBagTokens t,
    GbUiRenderBackend backend,
    Color? fg,
  ) {
    final rawColors = props['colors'] ?? props['gradient'];
    final colors = <Color>[];
    if (rawColors is List) {
      for (final c in rawColors) {
        final resolved = GrassBagUiAdapter.resolveColor(c, t);
        if (resolved != null) colors.add(resolved);
      }
    }
    final kind = switch (node.tag) {
      'RadialGradient' => 'radial',
      'AngularGradient' => 'angular',
      _ => (props['kind'] ?? 'linear').toString(),
    };
    return backend.buildGradient(
      context,
      colors: colors,
      kind: kind,
      begin: GbGradientBox.parseUnitPoint(props['startPoint']),
      end: GbGradientBox.parseUnitPoint(props['endPoint'], fallback: Alignment.bottomRight),
      width: _asDouble(props['width']),
      height: _asDouble(props['height']),
      cornerRadius: _asDouble(props['cornerRadius']) ?? 14.0,
      child: node.children.isNotEmpty ? _buildVStack(context, t, spacing: 6, fg: fg) : null,
    );
  }

  Widget _buildShareLink(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final item = (props['item'] ?? props['text'] ?? props['url'] ?? '').toString();
    final title = (props['title'] ?? props['label'] ?? _collectText(node.children)).toString().trim();
    return backend.buildButton(
      context,
      label: title.isNotEmpty ? title : '分享',
      icon: CupertinoIcons.share,
      variant: GbButtonVariant.secondary,
      height: _asDouble(props['height']) ?? 36.0,
      tier: tier,
      onTap: item.isEmpty
          ? null
          : () {
              unawaited(() async {
                if (GrassBagNativeBridge.instance.hasNativeChannel) {
                  await GrassBagNativeBridge.instance.shareText(item);
                } else {
                  await Clipboard.setData(ClipboardData(text: item));
                  onCopied?.call('分享内容');
                }
              }());
            },
    );
  }

  // ---------------------------------------------------------------------------
  // Interactive Controls (Button, Link, Toggle, Inputs, Sliders, Pickers)
  // ---------------------------------------------------------------------------

  Widget _buildButton(
    BuildContext context,
    GrassBagTokens t,
    GbUiRenderBackend backend,
    Color? fg,
  ) {
    final cb = _callbackProp(['action', 'onPress', 'onTap', 'onClick']);
    final role = (props['role'] ?? '').toString().trim().toLowerCase();
    final rawStyle = (props['buttonStyle'] ?? props['variant'] ?? '').toString().trim().toLowerCase();
    final style = rawStyle == 'automatic' ? '' : rawStyle;
    final title = props['title']?.toString() ?? props['label']?.toString();
    final sysImg = (props['systemImage'] ?? props['icon'])?.toString();
    final disabled = _asBool(props['disabled']);
    final isDestructive = role == 'destructive' || style == 'danger' || style == 'destructive';
    final tint = GrassBagUiAdapter.resolveColor(props['tint'] ?? props['accentColor'], t);
    final accentColor = isDestructive ? t.err : (tint ?? t.primary);

    final iosStyle = GrassBagIos27Style.of(context);
    final controlSize = (props['controlSize'] ?? '').toString().trim().toLowerCase();
    final double resolvedHeight = _asDouble(props['height']) ??
        switch (controlSize) {
          'mini' => 28.0,
          'small' => 34.0,
          'large' || 'extralarge' => 50.0,
          _ => 38.0,
        };
    final double fontSize = switch (controlSize) {
      'mini' => 12.0,
      'small' => 15.0,
      'large' || 'extralarge' => 17.0,
      _ => 17.0,
    };

    final borderShapeRaw = (props['buttonBorderShape'] ?? '').toString().trim().toLowerCase();
    final ShapeBorder btnShape = switch (borderShapeRaw) {
      'capsule' || 'pill' => const StadiumBorder(),
      'circle' => const CircleBorder(),
      _ => RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(10)),
    };

    final validChildren = [
      for (final c in node.children)
        if (c != null && c is! bool) c,
    ];
    final hasCustomVNodeChild = validChildren.any((c) {
      if (c is! ScriptingVNode) return false;
      if (c.tag != 'Text') return true;
      return style == 'plain' &&
          (c.props['background'] != null ||
              c.props['glassEffect'] != null ||
              c.props['frame'] != null ||
              c.props['padding'] != null);
    });
    final isCustomChildBtn = title == null && hasCustomVNodeChild;

    final inList = ScriptingListStyleScope.isInsideList(context) ||
        GbGroupedCardScope.isInside(context);
    final expanded = _asBool(props['expanded']);

    final isBordered = style == 'bordered';
    final isProminent = style == 'borderedprominent' ||
        style == 'primary' ||
        style == 'prominent';
    final isGlass = style == 'glass' || style == 'glassprominent';
    final hasExplicitChrome = isBordered || isProminent || isGlass;

    Widget wrapInteractive(Widget visual, {bool fullRowHitArea = false}) {
      Widget core = expanded ? SizedBox(width: double.infinity, child: visual) : visual;
      if (fullRowHitArea) {
        core = SizedBox(
          width: double.infinity,
          child: core,
        );
      }
      if (disabled) return Opacity(opacity: 0.44, child: core);
      return GbMiniAppAvoidanceRegion(
        weight: 2.2,
        label: 'button',
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GrassBagSpringTap(
            haptic: true,
            onTap: () => _fire(cb),
            child: core,
          ),
        ),
      );
    }

    Widget buildCustomChild(Color contentColor, {FontWeight? weight}) {
      final raw = validChildren.length == 1
          ? _renderChild(validChildren.first, fg: contentColor)
          : _buildHStack(context, t, fg: contentColor);
      return DefaultTextStyle.merge(
        style: TextStyle(
          color: contentColor,
          fontWeight: weight,
        ),
        child: IconTheme.merge(
          data: IconThemeData(color: contentColor),
          child: raw,
        ),
      );
    }

    // Custom child layout button WITHOUT explicit bordered/prominent/glass style
    if (isCustomChildBtn && !hasExplicitChrome) {
      final childColor = style == 'plain'
          ? (isDestructive ? t.err : (fg ?? t.text))
          : (isDestructive ? t.err : (fg ?? accentColor));
      final inner = buildCustomChild(childColor);
      return wrapInteractive(
        inList
            ? Align(alignment: Alignment.centerLeft, child: inner)
            : inner,
        fullRowHitArea: inList,
      );
    }

    final labelText = (title ?? _collectText(node.children)).trim();
    final fallbackLabel = node.tag == 'EditButton' ? '编辑' : '操作';
    final displayLabel = labelText.isNotEmpty ? labelText : fallbackLabel;
    final resolvedIcon = sysImg != null && sysImg.isNotEmpty
        ? GrassBagUiAdapter.resolveIcon(sysImg)
        : null;
    final isCircleShape = borderShapeRaw == 'circle';
    final labelStyleRaw = props['labelStyle']?.toString().trim().toLowerCase() ?? '';
    final isIconOnlyBtn = !isCustomChildBtn &&
        resolvedIcon != null &&
        (labelText.isEmpty || labelStyleRaw == 'icononly');
    final btnHorizPad = isCircleShape ? 0.0 : (isIconOnlyBtn ? 10.0 : 14.0);

    // Authentic SwiftUI default (`automatic`) / `borderless` / `plain` / `ghost`:
    // - Outside List/Form: borderless tinted text (17pt accentColor, NO 40pt solid pill)
    // - Inside List/Form: full-row tappable borderless label (17pt accentColor)
    if (!hasExplicitChrome) {
      final textColor = style == 'plain'
          ? (isDestructive ? t.err : (fg ?? t.text))
          : accentColor;
      if (isIconOnlyBtn) {
        return wrapInteractive(
          Padding(
            padding: const EdgeInsets.all(4),
            child: Icon(resolvedIcon, size: fontSize + 2.0, color: textColor),
          ),
        );
      }
      final content = Row(
        mainAxisSize: (expanded || inList) ? MainAxisSize.max : MainAxisSize.min,
        mainAxisAlignment: inList ? MainAxisAlignment.start : MainAxisAlignment.center,
        children: [
          if (resolvedIcon != null) ...[
            Icon(resolvedIcon, size: fontSize + 1.0, color: textColor),
            const SizedBox(width: 6),
          ],
          Flexible(
            child: Text(
              displayLabel,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: fontSize,
                fontWeight: role == 'cancel' ? FontWeight.w600 : FontWeight.w400,
                letterSpacing: -0.41,
                height: 22.0 / 17.0,
                color: textColor,
              ),
            ),
          ),
        ],
      );
      return wrapInteractive(
        inList
            ? content
            : Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                child: content,
              ),
        fullRowHitArea: inList,
      );
    }

    Widget buildStyledBtnContent(Color contentColor) {
      if (isCustomChildBtn) {
        return buildCustomChild(contentColor, weight: FontWeight.w600);
      }
      if (isIconOnlyBtn) {
        return Center(
          child: Icon(resolvedIcon, size: fontSize + 1.0, color: contentColor),
        );
      }
      return LayoutBuilder(
        builder: (_, box) {
          final tight = box.hasBoundedWidth && box.maxWidth < 40;
          final showIcon = resolvedIcon != null && (!tight || displayLabel.trim().isEmpty);
          final showGap = showIcon && displayLabel.trim().isNotEmpty && !tight;
          return Row(
            mainAxisSize: expanded ? MainAxisSize.max : MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (showIcon) ...[
                Icon(resolvedIcon, size: fontSize, color: contentColor),
                if (showGap) const SizedBox(width: 6),
              ],
              if (displayLabel.trim().isNotEmpty)
                Flexible(
                  child: Text(
                    displayLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: fontSize,
                      fontWeight: FontWeight.w500,
                      letterSpacing: -0.41,
                      color: contentColor,
                    ),
                  ),
                ),
            ],
          );
        },
      );
    }

    // Authentic iOS SwiftUI `bordered` (`UIButton.Configuration.tinted()` light tinted rounded button)
    if (isBordered) {
      final fgCol = iosStyle.isDark
          ? Color.lerp(accentColor, Colors.white, 0.18)!
          : accentColor;
      return wrapInteractive(
        Container(
          constraints: BoxConstraints(minHeight: resolvedHeight),
          width: isCircleShape ? resolvedHeight : null,
          padding: EdgeInsets.symmetric(
            horizontal: btnHorizPad,
            vertical: isCircleShape ? 0.0 : 7.0,
          ),
          alignment: isCircleShape ? Alignment.center : null,
          decoration: ShapeDecoration(
            color: accentColor.withValues(alpha: iosStyle.isDark ? 0.22 : 0.14),
            shape: btnShape,
          ),
          child: buildStyledBtnContent(fgCol),
        ),
      );
    }

    // Authentic iOS 27 SwiftUI `glass` / `glassProminent` optical crystal Liquid Glass capsule
    if (isGlass) {
      final prominent = style == 'glassprominent';
      final shellTheme = resolveMiniAppShellTheme(context, tier: tier);
      final effectiveTier = resolveMiniAppFloatingGlassTier(shellTheme, tier: tier);
      final fgCol = prominent
          ? MiniAppThemeColorUtils.accessibleOnColor(accentColor)
          : (iosStyle.isDark
              ? Color.lerp(accentColor, Colors.white, 0.18)!
              : accentColor);
      if (isCircleShape && resolvedIcon != null && isIconOnlyBtn) {
        return GbMiniAppAvoidanceRegion(
          weight: 2.2,
          label: 'button',
          child: Opacity(
            opacity: disabled ? 0.44 : 1.0,
            child: IgnorePointer(
              ignoring: disabled,
              child: GrassBagGlassCircleButton(
                icon: resolvedIcon,
                tier: effectiveTier,
                size: resolvedHeight,
                iconSize: fontSize + 1.0,
                iconColor: fgCol,
                tintColor: prominent ? accentColor : tint,
                clearGlass: !prominent,
                onTap: () => _fire(cb),
              ),
            ),
          ),
        );
      }
      final pill = GrassBagGlassPillButton(
        tier: effectiveTier,
        height: resolvedHeight,
        borderRadius: borderShapeRaw == 'roundedrectangle' ? 12.0 : 999.0,
        prominent: prominent,
        clearGlass: !prominent,
        tintColor: prominent ? accentColor : tint,
        padding: EdgeInsets.symmetric(horizontal: btnHorizPad),
        onTap: () => _fire(cb),
        child: buildStyledBtnContent(fgCol),
      );
      final core = expanded ? SizedBox(width: double.infinity, child: pill) : pill;
      return GbMiniAppAvoidanceRegion(
        weight: 2.2,
        label: 'button',
        child: Opacity(
          opacity: disabled ? 0.44 : 1.0,
          child: IgnorePointer(ignoring: disabled, child: core),
        ),
      );
    }

    // Authentic iOS SwiftUI `borderedProminent` / `primary` (solid accentColor rounded button,
    // including custom VNode children such as `<HStack>...</HStack>`!)
    final fgCol = accentColor == t.primary
        ? t.onPrimary
        : MiniAppThemeColorUtils.accessibleOnColor(accentColor);
    return wrapInteractive(
      Container(
        constraints: BoxConstraints(minHeight: resolvedHeight),
        width: isCircleShape ? resolvedHeight : null,
        padding: EdgeInsets.symmetric(
          horizontal: btnHorizPad,
          vertical: isCircleShape ? 0.0 : 7.0,
        ),
        alignment: isCircleShape ? Alignment.center : null,
        decoration: ShapeDecoration(
          color: accentColor,
          shape: btnShape,
        ),
        child: buildStyledBtnContent(fgCol),
      ),
    );
  }

  static bool _isSupportedLinkUrl(String url) {
    final l = url.toLowerCase();
    return l.startsWith('https://') ||
        l.startsWith('http://') ||
        l.startsWith('mailto:') ||
        l.startsWith('tel:') ||
        l.startsWith('sms:');
  }

  Widget _buildLink(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final title = (props['title'] ?? _collectText(node.children)).toString().trim();
    final url = (props['destination'] ?? props['url'] ?? '').toString().trim();
    final canOpen = _isSupportedLinkUrl(url);
    final tint = GrassBagUiAdapter.resolveColor(props['tint'], t) ?? t.primary;
    final hasCustomVNode = node.children.any((c) => c is ScriptingVNode && c.tag != 'Text');

    void openUrl() {
      if (canOpen) {
        unawaited(GrassBagNativeBridge.instance.openExternalUrl(url));
      }
    }

    if (hasCustomVNode) {
      final inner = _buildHStack(context, t, fg: tint);
      if (!canOpen) return inner;
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GrassBagSpringTap(
          haptic: true,
          onTap: openUrl,
          child: inner,
        ),
      );
    }

    final linkRow = Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              title.isNotEmpty ? title : url,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w500,
                color: canOpen ? tint : t.text3,
              ),
            ),
          ),
          const SizedBox(width: 5),
          Icon(
            CupertinoIcons.arrow_up_right_square,
            size: 15,
            color: canOpen ? tint.withValues(alpha: 0.85) : t.text3,
          ),
        ],
      ),
    );
    if (!canOpen) return linkRow;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GrassBagSpringTap(
        haptic: true,
        onTap: openUrl,
        child: linkRow,
      ),
    );
  }

  Widget _buildToggle(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final rawVal = props['value'] ?? props['isOn'] ?? props['checked'];
    final obs = _extractObservable(rawVal);
    final value = _asBool(rawVal);
    final cb = _callbackProp(['onChanged', 'onChange', 'onValueChange']);
    final tint = GrassBagUiAdapter.resolveColor(props['tint'] ?? props['color'], t);
    final toggleStyle = (props['toggleStyle'] ?? 'switch').toString().trim().toLowerCase();
    final title = (props['title'] ?? props['label'] ?? _collectText(node.children)).toString().trim();
    final subtitle = props['subtitle']?.toString();
    final sysImg = (props['systemImage'] ?? props['icon'])?.toString();
    final disabled = _asBool(props['disabled']);
    final canInteract = !disabled && (obs != null || cb != null);

    void handleChanged(bool next) {
      if (!canInteract) return;
      obs?.setValue(next);
      if (cb != null) _fire(cb, [next]);
    }

    // Authentic iOS `toggleStyle="button"` (selectable tinted capsule)
    if (toggleStyle == 'button') {
      final accent = tint ?? t.primary;
      final pill = AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: ShapeDecoration(
          color: value ? accent : accent.withValues(alpha: t.isDark ? 0.18 : 0.11),
          shape: const StadiumBorder(),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (sysImg != null && sysImg.isNotEmpty) ...[
              Icon(
                GrassBagUiAdapter.resolveIcon(sysImg),
                size: 15,
                color: value ? Colors.white : accent,
              ),
              if (title.isNotEmpty) const SizedBox(width: 6),
            ],
            if (title.isNotEmpty)
              Text(
                title,
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w600,
                  color: value ? Colors.white : accent,
                ),
              ),
          ],
        ),
      );
      if (!canInteract) return Opacity(opacity: 0.48, child: pill);
      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GrassBagSpringTap(
          haptic: true,
          onTap: () => handleChanged(!value),
          child: pill,
        ),
      );
    }

    // Authentic iOS circular checkbox toggle (`toggleStyle="checkbox"`)
    if (toggleStyle == 'checkbox') {
      final accent = tint ?? t.primary;
      final titleWidget = Text(title, style: TextStyle(fontSize: 15, color: t.text));
      return MouseRegion(
        cursor: canInteract ? SystemMouseCursors.click : SystemMouseCursors.basic,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: canInteract
              ? () {
                  HapticFeedback.selectionClick();
                  handleChanged(!value);
                }
              : null,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              mainAxisSize: (title.isEmpty || insideHorizontal) ? MainAxisSize.min : MainAxisSize.max,
              children: [
                AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  width: 22,
                  height: 22,
                  decoration: BoxDecoration(
                    color: value ? accent : Colors.transparent,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: value ? accent : t.text3.withValues(alpha: 0.55),
                      width: 1.6,
                    ),
                  ),
                  child: value
                      ? const Icon(CupertinoIcons.checkmark, size: 13.5, color: Colors.white)
                      : null,
                ),
                if (title.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  if (insideHorizontal) titleWidget else Expanded(child: titleWidget),
                ],
              ],
            ),
          ),
        ),
      );
    }

    final sw = backend.buildSwitch(
      context,
      value: value,
      activeColor: tint,
      tier: tier,
      onChanged: canInteract ? handleChanged : null,
    );

    final hasCustomVNode = props['title'] == null &&
        props['label'] == null &&
        node.children.any((c) => c is ScriptingVNode && c.tag != 'Text');
    if (title.isEmpty && !hasCustomVNode) return sw;

    final labelContent = hasCustomVNode
        ? _buildHStack(context, t)
        : Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                style: TextStyle(fontSize: 15, fontWeight: FontWeight.w400, color: t.text),
              ),
              if (subtitle != null && subtitle.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(subtitle, style: TextStyle(fontSize: 12.5, color: t.text3)),
                ),
            ],
          );

    return ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 40),
      child: Row(
        mainAxisSize: insideHorizontal ? MainAxisSize.min : MainAxisSize.max,
        children: [
          if (sysImg != null && sysImg.isNotEmpty && !hasCustomVNode) ...[
            GrassBagFrostedIconBadge(
              icon: GrassBagUiAdapter.resolveIcon(sysImg),
              accent: tint ?? t.primary,
              size: 30,
              iconSize: 15,
            ),
            const SizedBox(width: 10),
          ],
          if (insideHorizontal) labelContent else Expanded(child: labelContent),
          const SizedBox(width: 10),
          sw,
        ],
      ),
    );
  }

  Widget _buildTextField(BuildContext context, GbUiRenderBackend backend) {
    final isSecure = node.tag == 'SecureField';
    final isEditor = node.tag == 'TextEditor';
    final rawVal = props['value'] ?? props['text'];
    final obs = _extractObservable(rawVal);
    final value = (_unwrapProp(rawVal) ?? '').toString();
    final rawTitle = props['title']?.toString() ?? props['label']?.toString();
    final label = insideHorizontal ? null : rawTitle;
    final prompt = (props['prompt'] ?? props['placeholder'] ?? rawTitle ?? '请输入…').toString();
    final maxLines = isSecure
        ? 1
        : ((props['maxLines'] as num?)?.toInt() ?? (isEditor ? 5 : 1));
    final onChange = _callbackProp(['onChanged', 'onChange', 'onChangeText']);
    final onSubmit = _callbackProp(['onSubmit', 'onSubmitted']);

    return _ScControlledTextField(
      value: value,
      label: label,
      placeholder: prompt,
      maxLines: maxLines,
      obscureText: isSecure,
      backend: backend,
      onChanged: (v) {
        obs?.setValue(v);
        if (onChange != null) _fire(onChange, [v]);
      },
      onSubmitted: onSubmit != null ? (v) => _fire(onSubmit, [v]) : null,
    );
  }

  Widget _buildSearchBar(BuildContext context, GbUiRenderBackend backend) {
    final rawVal = props['value'] ?? props['text'];
    final obs = _extractObservable(rawVal);
    final value = (_unwrapProp(rawVal) ?? '').toString();
    final placeholder = (props['placeholder'] ?? props['prompt'] ?? '搜索…').toString();
    final onChange = _callbackProp(['onChanged', 'onChange', 'onChangeText']);
    final onSubmit = _callbackProp(['onSubmit', 'onSubmitted']);
    return _ScIos27SearchBar(
      value: value,
      placeholder: placeholder,
      tier: tier,
      onChanged: (v) {
        obs?.setValue(v);
        if (onChange != null) _fire(onChange, [v]);
      },
      onSubmitted: onSubmit != null ? (v) => _fire(onSubmit, [v]) : null,
    );
  }

  Widget _buildSlider(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final min = _asDouble(props['min']) ?? 0.0;
    final max = _asDouble(props['max']) ?? 100.0;
    final safeMax = max > min ? max : min + 1.0;
    final rawVal = props['value'];
    final obs = _extractObservable(rawVal);
    final val = (_asDouble(rawVal) ?? min).clamp(min, safeMax);
    final step = _asDouble(props['step']);
    final divisions = (step != null && step > 0) ? ((safeMax - min) / step).round().clamp(1, 200) : null;
    final label = (props['label'] ?? props['title'] ?? '').toString();
    final unit = (props['unit'] ?? '').toString();
    final cb = _callbackProp(['onChanged', 'onChange', 'onValueChange']);
    final tint = GrassBagUiAdapter.resolveColor(props['tint'] ?? props['color'], t);
    final canInteract = obs != null || cb != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (label.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w400, color: t.text),
                  ),
                ),
                Text(
                  '${val == val.roundToDouble() ? val.round() : val.toStringAsFixed(1)}$unit',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: tint ?? t.primary,
                  ),
                ),
              ],
            ),
          ),
        backend.buildSlider(
          context,
          value: val,
          min: min,
          max: safeMax,
          divisions: divisions,
          activeColor: tint,
          tier: tier,
          onChanged: canInteract
              ? (next) {
                  obs?.setValue(next);
                  if (cb != null) _fire(cb, [next]);
                }
              : null,
        ),
      ],
    );
  }

  Widget _buildStepper(BuildContext context, GbUiRenderBackend backend) {
    final rawVal = props['value'];
    final obs = _extractObservable(rawVal);
    final unwrapped = _unwrapProp(rawVal);
    final val = (unwrapped is num) ? unwrapped : (_asDouble(rawVal) ?? 0);
    final min = (props['min'] is num) ? (props['min'] as num) : (_asDouble(props['min']) ?? 0);
    final max = (props['max'] is num) ? (props['max'] as num) : (_asDouble(props['max']) ?? 100);
    final step = (props['step'] is num) ? (props['step'] as num) : (_asDouble(props['step']) ?? 1);
    final label = (props['title'] ?? props['label'] ?? _collectText(node.children)).toString();
    final unit = (props['unit'] ?? '').toString();
    final onChanged = _callbackProp(['onChanged', 'onChange']);
    final onInc = _callbackProp(['onIncrement']);
    final onDec = _callbackProp(['onDecrement']);

    return backend.buildStepper(
      context,
      value: val,
      min: min,
      max: max,
      step: step,
      label: label.isNotEmpty ? label : null,
      unit: unit,
      onChanged: (next) {
        obs?.setValue(next);
        if (onChanged != null) {
          _fire(onChanged, [next]);
        } else if (next > val && onInc != null) {
          _fire(onInc);
        } else if (next < val && onDec != null) {
          _fire(onDec);
        }
      },
    );
  }

  Widget _buildPicker(BuildContext context, GbUiRenderBackend backend) {
    final title = (props['title'] ?? props['label'])?.toString();
    final rawVal = props['value'] ?? props['selection'];
    final obs = _extractObservable(rawVal);
    final unwrappedSel = _unwrapProp(rawVal);
    final selected = (unwrappedSel ?? '').toString();
    final style = (props['pickerStyle'] ?? props['style'] ?? 'menu').toString().toLowerCase();
    final cb = _callbackProp(['onChanged', 'onChange', 'onValueChange']);
    final canInteract = obs != null || cb != null;

    final options = <GbPickerOption>[];
    final rawOpts = props['options'];
    if (rawOpts is List) {
      for (final o in rawOpts) {
        if (o is Map) {
          final v = (o['value'] ?? o['tag'] ?? o['label'] ?? '').toString();
          final l = (o['label'] ?? o['title'] ?? v).toString();
          final iconStr = (o['systemImage'] ?? o['icon'])?.toString();
          options.add(
            GbPickerOption(
              value: v,
              label: l,
              subtitle: o['subtitle']?.toString(),
              icon: iconStr != null && iconStr.isNotEmpty
                  ? GrassBagUiAdapter.resolveIcon(iconStr)
                  : null,
            ),
          );
        } else {
          final s = o.toString();
          options.add(GbPickerOption(value: s, label: s));
        }
      }
    }
    // SwiftUI/Scripting pattern: <Picker><Text tag="a">Alpha</Text></Picker>
    if (options.isEmpty) {
      for (var i = 0; i < node.children.length; i++) {
        final c = node.children[i];
        if (c is ScriptingVNode) {
          final label = _collectText(c.children).trim();
          final tagVal = (c.props['tag'] ?? c.props['value'] ?? (label.isNotEmpty ? label : '$i'))
              .toString();
          final iconStr = (c.props['systemImage'] ?? c.props['icon'])?.toString();
          options.add(
            GbPickerOption(
              value: tagVal,
              label: label.isNotEmpty ? label : tagVal,
              icon: iconStr != null && iconStr.isNotEmpty
                  ? GrassBagUiAdapter.resolveIcon(iconStr)
                  : null,
            ),
          );
        }
      }
    }

    void emitPick(String chosen) {
      final Object typed = unwrappedSel is num ? (num.tryParse(chosen) ?? chosen) : (num.tryParse(chosen) ?? chosen);
      obs?.setValue(typed);
      if (cb != null) _fire(cb, [typed]);
    }

    if (style == 'segmented' && options.isNotEmpty) {
      final idx = options.indexWhere((o) => o.value == selected);
      return ScriptingIos27SegmentedControl(
        labels: [for (final o in options) o.label],
        selectedIndex: idx >= 0 ? idx : 0,
        tier: tier,
        onSelected: (nextIdx) {
          if (canInteract && nextIdx >= 0 && nextIdx < options.length) {
            emitPick(options[nextIdx].value);
          }
        },
      );
    }

    return backend.buildPicker(
      context,
      title: title,
      options: options,
      selectedValue: selected,
      style: style,
      tier: tier,
      onChanged: canInteract ? emitPick : null,
    );
  }

  Widget _buildSegmented(BuildContext context, GbUiRenderBackend backend) {
    final rawOpts = props['options'];
    final labels = rawOpts is List
        ? [for (final o in rawOpts) o.toString()]
        : const <String>[];
    if (labels.isEmpty) return const SizedBox.shrink();
    final rawVal = props['value'] ?? props['selectedIndex'] ?? 0;
    final obs = _extractObservable(rawVal);
    final unwrapped = _unwrapProp(rawVal);
    final idx = unwrapped is num
        ? unwrapped.toInt().clamp(0, labels.length - 1)
        : math.max(0, labels.indexOf(unwrapped.toString()));
    final cb = _callbackProp(['onChanged', 'onChange', 'onSelected']);
    return ScriptingIos27SegmentedControl(
      labels: labels,
      selectedIndex: idx,
      tier: tier,
      onSelected: (next) {
        obs?.setValue(unwrapped is String ? labels[next] : next);
        if (cb != null) _fire(cb, [next]);
      },
    );
  }

  Widget _buildDatePicker(BuildContext context, GbUiRenderBackend backend) {
    final title = (props['title'] ?? props['label'] ?? '选择日期').toString();
    final mode = (props['displayedComponents'] ?? props['mode'] ?? 'date').toString();
    final rawVal = props['value'] ?? props['selection'];
    final obs = _extractObservable(rawVal);
    final unwrapped = _unwrapProp(rawVal);
    DateTime current;
    if (unwrapped is Map && unwrapped['__gb_date__'] is DateTime) {
      current = unwrapped['__gb_date__'] as DateTime;
    } else if (unwrapped is num) {
      current = DateTime.fromMillisecondsSinceEpoch(unwrapped.toInt());
    } else if (unwrapped is String && unwrapped.trim().isNotEmpty) {
      current = DateTime.tryParse(unwrapped.trim()) ?? DateTime.now();
    } else {
      current = DateTime.now();
    }
    final cb = _callbackProp(['onChanged', 'onChange']);
    final canInteract = obs != null || cb != null;
    return backend.buildDatePicker(
      context,
      title: title,
      value: current,
      mode: mode,
      tier: tier,
      onChanged: canInteract
          ? (dt) {
              final iso = dt.toIso8601String();
              obs?.setValue(unwrapped is num ? dt.millisecondsSinceEpoch : iso);
              if (cb != null) _fire(cb, [iso]);
            }
          : null,
    );
  }

  Widget _buildColorPicker(BuildContext context, GbUiRenderBackend backend) {
    final title = (props['title'] ?? props['label'] ?? '选择颜色').toString();
    final rawVal = props['value'] ?? props['selection'];
    final obs = _extractObservable(rawVal);
    final hex = (_unwrapProp(rawVal) ?? '#007AFF').toString();
    final cb = _callbackProp(['onChanged', 'onChange']);
    final canInteract = obs != null || cb != null;
    return backend.buildColorPicker(
      context,
      title: title,
      hexColor: hex,
      onChanged: canInteract
          ? (next) {
              obs?.setValue(next);
              if (cb != null) _fire(cb, [next]);
            }
          : null,
    );
  }

  Widget _buildProgressView(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final val = _asDouble(props['value']);
    final total = _asDouble(props['total']) ?? 1.0;
    final label = (props['title'] ?? props['label'] ?? _collectText(node.children)).toString().trim();
    final tint = GrassBagUiAdapter.resolveColor(props['tint'] ?? props['color'], t);
    final style = (props['progressViewStyle'] ?? props['style'] ?? '').toString().trim().toLowerCase();

    if (val == null) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          GrassBagActivityIndicator(color: tint ?? t.primary),
          if (label.isNotEmpty) ...[
            const SizedBox(width: 8),
            Text(label, style: TextStyle(fontSize: 13.5, color: t.text2)),
          ],
        ],
      );
    }
    final ratio = total > 0 ? (val / total).clamp(0.0, 1.0) : 0.0;
    if (style == 'circular') {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 24,
            height: 24,
            child: CustomPaint(
              painter: _ScCircularProgressPainter(
                ratio: ratio,
                color: tint ?? t.primary,
                trackColor: t.fill2,
              ),
            ),
          ),
          if (label.isNotEmpty) ...[
            const SizedBox(width: 8),
            Text(label, style: TextStyle(fontSize: 13.5, color: t.text2)),
          ],
        ],
      );
    }
    if (tint != null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (label.isNotEmpty) ...[
            Row(
              children: [
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: t.text2),
                  ),
                ),
                Text(
                  '${(ratio * 100).round()}%',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: tint,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
          ],
          GrassBagProgressBar(
            value: ratio,
            height: 6.0,
            trackColor: t.fill1,
            color: tint,
          ),
        ],
      );
    }
    return backend.buildProgress(
      context,
      ratio: ratio,
      label: label.isNotEmpty ? label : null,
      tone: _asTone(props['tone'], fallback: GbSemanticTone.accent),
    );
  }

  Widget _buildGauge(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final value = _asDouble(props['value']) ?? 0.0;
    final min = _asDouble(props['min']) ?? 0.0;
    final max = _asDouble(props['max']) ?? 100.0;
    final style = (props['gaugeStyle'] ?? props['style'] ?? 'circular').toString().toLowerCase();
    return backend.buildGauge(
      context,
      value: value,
      min: min,
      max: max,
      label: (props['label'] ?? props['title'])?.toString(),
      currentValueLabel: props['currentValueLabel']?.toString(),
      minLabel: props['minLabel']?.toString(),
      maxLabel: props['maxLabel']?.toString(),
      color: GrassBagUiAdapter.resolveColor(props['tint'] ?? props['color'], t),
      size: _asDouble(props['size']) ?? 78.0,
      linear: style.contains('linear'),
    );
  }

  Widget _buildSpacer() {
    final minLen = _asDouble(props['minLength']) ?? _asDouble(props['size']) ?? _asDouble(props['height']);
    if (insideHorizontal) {
      return minLen != null ? SizedBox(width: minLen) : const Spacer();
    }
    return SizedBox(height: minLen ?? 12.0);
  }

  Widget _buildMenu(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final rawLabel = props['label'];
    final title = (props['title'] ?? (rawLabel is String ? rawLabel : null) ?? '更多操作').toString();
    final sysImg = (props['systemImage'] ??
            props['icon'] ??
            (rawLabel is ScriptingVNode ? rawLabel.props['systemName'] : null) ??
            'ellipsis.circle')
        .toString();

    // Recursively flatten <Section>, <Divider>, <Group>, and <Button> items for authentic iOS UIMenu!
    final menuEntries = <GrassBagContextMenuItem>[];
    var pendingDivider = false;
    void collectMenuNodes(List<Object?> list) {
      for (final raw in list) {
        if (raw is! ScriptingVNode) continue;
        if (raw.tag == 'Divider') {
          if (menuEntries.isNotEmpty) pendingDivider = true;
          continue;
        }
        if (raw.tag == 'Section' || raw.tag == 'Group' || raw.isFragment) {
          if (menuEntries.isNotEmpty) pendingDivider = true;
          collectMenuNodes(raw.children);
          if (menuEntries.isNotEmpty) pendingDivider = true;
          continue;
        }
        final itemLabel = (raw.props['title'] ?? raw.props['label'] ?? _collectText(raw.children))
            .toString()
            .trim();
        final itemIcon = (raw.props['systemImage'] ?? raw.props['icon'])?.toString();
        final isDestructive = raw.props['role']?.toString().toLowerCase() == 'destructive';
        final isSelected = _asBool(raw.props['selected']);
        final isDisabled = _asBool(raw.props['disabled']);
        final cb = raw.props['action'] ?? raw.props['onPress'] ?? raw.props['onTap'];
        menuEntries.add(
          GrassBagContextMenuItem(
            label: itemLabel.isNotEmpty ? itemLabel : '操作',
            subtitle: raw.props['subtitle']?.toString(),
            icon: isSelected
                ? CupertinoIcons.checkmark
                : (itemIcon != null && itemIcon.isNotEmpty
                    ? GrassBagUiAdapter.resolveIcon(itemIcon)
                    : CupertinoIcons.chevron_right),
            destructive: isDestructive,
            selected: isSelected,
            enabled: !isDisabled,
            dividerBefore: pendingDivider && menuEntries.isNotEmpty,
            onTap: () => _fire(cb),
          ),
        );
        pendingDivider = false;
      }
    }

    collectMenuNodes(node.children);

    void openMenu(BuildContext triggerCtx) {
      if (menuEntries.isEmpty) return;
      HapticFeedback.selectionClick();
      final ro = triggerCtx.findRenderObject();
      if (ro is RenderBox && ro.hasSize && ro.attached) {
        final rect = ro.localToGlobal(Offset.zero) & ro.size;
        unawaited(
          showGrassBagGlassContextMenu(
            triggerCtx,
            tier: tier,
            targetRect: rect,
            globalAnchor: rect.bottomCenter,
            items: menuEntries,
          ),
        );
        return;
      }
      unawaited(
        showGrassBagSheet<void>(
          triggerCtx,
          title: title,
          bodyBuilder: (sheetCtx) => GrassBagSheetSection(
            children: [
              for (final item in menuEntries)
                GrassBagListTile(
                  leading: Icon(item.icon, size: 18, color: item.destructive ? t.err : t.primary),
                  title: Text(
                    item.label,
                    style: TextStyle(
                      color: item.destructive ? t.err : t.text,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  onTap: () {
                    Navigator.of(sheetCtx).pop();
                    item.onTap();
                  },
                ),
            ],
          ),
        ),
      );
    }

    return Builder(
      builder: (triggerCtx) {
        if (rawLabel is ScriptingVNode) {
          return MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GrassBagSpringTap(
              haptic: true,
              onTap: () => openMenu(triggerCtx),
              child: _renderChild(rawLabel, fg: t.primary),
            ),
          );
        }

        if (GbGroupedCardScope.isInside(triggerCtx)) {
          return MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GrassBagSpringTap(
              haptic: true,
              onTap: () => openMenu(triggerCtx),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 36),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      Icon(GrassBagUiAdapter.resolveIcon(sysImg), size: 18, color: t.primary),
                      const SizedBox(width: 9),
                      Expanded(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w500, color: t.primary),
                        ),
                      ),
                      Icon(CupertinoIcons.chevron_up_chevron_down, size: 13, color: t.text3),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        final isIconOnlyMenu =
            (props['labelStyle']?.toString().trim().toLowerCase() ?? '') == 'icononly';
        if (isIconOnlyMenu) {
          return GrassBagGlassCircleButton(
            icon: GrassBagUiAdapter.resolveIcon(sysImg),
            size: 34,
            iconSize: 16,
            tooltip: title,
            tier: tier,
            onTap: () => openMenu(triggerCtx),
          );
        }

        return backend.buildButton(
          triggerCtx,
          label: title,
          icon: GrassBagUiAdapter.resolveIcon(sysImg),
          variant: GbButtonVariant.secondary,
          height: 36,
          tier: tier,
          onTap: () => openMenu(triggerCtx),
        );
      },
    );
  }

  Widget _buildEmptyView(
    BuildContext context,
    GrassBagTokens t,
    GbUiRenderBackend backend,
  ) {
    final iosStyle = GrassBagIos27Style.of(context);
    final title = (props['title'] ?? '暂无内容').toString();
    final desc = (props['description'] ?? props['subtitle'])?.toString();
    final iconName = (props['systemImage'] ?? props['icon'] ?? 'tray').toString();
    final actionLabel = (props['actionLabel'] ?? props['buttonTitle'])?.toString();
    final actionIconRaw = props['actionIcon']?.toString();
    final cb = _callbackProp(['onAction', 'action']);
    final secondaryLabel = props['secondaryActionLabel']?.toString();
    final secondaryIconRaw = props['secondaryActionIcon']?.toString();
    final secondaryCb = _callbackProp(['onSecondaryAction']);
    final accent = _resolveAccentOverride(props['accentColor'] ?? props['tint'], t, iosStyle);
    return ScriptingEmptyState(
      icon: GrassBagUiAdapter.resolveIcon(iconName),
      title: title,
      subtitle: desc,
      accentColor: accent,
      actionLabel: actionLabel,
      actionIcon: actionIconRaw != null && actionIconRaw.trim().isNotEmpty
          ? GrassBagUiAdapter.resolveIcon(actionIconRaw)
          : null,
      onAction: cb != null ? () => _fire(cb) : null,
      primaryAction: _asBool(props['primaryAction'], fallback: true),
      secondaryActionLabel: secondaryLabel,
      secondaryActionIcon:
          secondaryIconRaw != null && secondaryIconRaw.trim().isNotEmpty
              ? GrassBagUiAdapter.resolveIcon(secondaryIconRaw)
              : null,
      onSecondaryAction: secondaryCb != null ? () => _fire(secondaryCb) : null,
      tier: tier,
    );
  }

  Color? _resolveAccentOverride(
    Object? rawColor,
    GrassBagTokens t,
    GrassBagIos27Style iosStyle,
  ) {
    if (rawColor != null) {
      final parsed =
          MiniAppThemeColorUtils.parseColor(rawColor, isDark: iosStyle.isDark) ??
              GrassBagUiAdapter.resolveColor(rawColor, t);
      if (parsed != null) return parsed;
    }
    if (props['tone'] != null) {
      return switch (_asTone(props['tone'])) {
        GbSemanticTone.ok => iosStyle.ok,
        GbSemanticTone.warn => iosStyle.warn,
        GbSemanticTone.error => iosStyle.error,
        GbSemanticTone.muted => iosStyle.textMuted,
        _ => iosStyle.primary,
      };
    }
    return null;
  }

  Widget _buildAnimatedNumber(BuildContext context, GrassBagTokens t) {
    final iosStyle = GrassBagIos27Style.of(context);
    final rawVal = _asDouble(props['value'] ?? _collectText(node.children)) ?? 0.0;
    final prefix = (props['prefix'] ?? '').toString();
    final suffix = (props['suffix'] ?? '').toString();
    final rawDec = props['decimals'] ?? props['fractionDigits'];
    final decimals = rawDec is num && rawDec.isFinite ? rawDec.toInt() : null;
    final durationMs =
        (_asDouble(props['durationMs'] ?? props['duration']) ?? 520.0).round();
    final fontSize = _asDouble(props['fontSize']) ?? 28.0;
    final color = _resolveAccentOverride(
      props['color'] ?? props['foregroundColor'] ?? props['tint'],
      t,
      iosStyle,
    );
    final alignStr = (props['textAlign'] ?? '').toString().trim().toLowerCase();
    final textAlign = switch (alignStr) {
      'center' => TextAlign.center,
      'right' || 'trailing' => TextAlign.right,
      _ => TextAlign.start,
    };
    return ScriptingAnimatedNumber(
      value: rawVal,
      prefix: prefix,
      suffix: suffix,
      decimals: decimals,
      durationMs: durationMs,
      fontSize: fontSize,
      color: color,
      grouping: _asBool(props['grouping'] ?? props['formatThousands']),
      textAlign: textAlign,
    );
  }

  Widget _buildReorderableList(
    BuildContext context,
    GrassBagTokens t,
    Color? fg,
  ) {
    final spacing = _asDouble(props['spacing']) ?? 8.0;
    final showDragHandle =
        _asBool(props['showDragHandle'] ?? props['dragHandle'], fallback: true);
    final surfaceItems = _asBool(props['surfaceItems'], fallback: true);
    final shrinkWrap = _asBool(props['shrinkWrap'], fallback: true);
    final onReorderCb = _callbackProp(['onReorder', 'onMove']);

    final items = <ScriptingReorderableItem>[];
    final dataProp = props['data'];
    final builder = props['builder'] ??
        props['itemBuilder'] ??
        props['renderItem'] ??
        (node.children.length == 1 && node.children.first is ScriptingCallable
            ? node.children.first
            : null);

    if (dataProp != null && builder is ScriptingCallable) {
      final rawList = _unwrapProp(dataProp);
      if (rawList is List) {
        for (var i = 0; i < rawList.length; i++) {
          final entry = rawList[i];
          final built = builder.callSync([entry, i]);
          if (built == null || built is bool) continue;
          final keyStr = (built is ScriptingVNode && built.key != null)
              ? built.key.toString()
              : (entry is Map && entry['id'] != null
                  ? entry['id'].toString()
                  : 'idx-$i');
          items.add(
            ScriptingReorderableItem(
              itemKey: keyStr,
              child: _renderChild(built, fg: fg),
            ),
          );
        }
      }
    } else {
      void collect(List<Object?> children) {
        for (var i = 0; i < children.length; i++) {
          final c = children[i];
          if (c == null || c is bool) continue;
          if (c is List) {
            collect(c);
            continue;
          }
          final keyStr = (c is ScriptingVNode && c.key != null)
              ? c.key.toString()
              : (c is ScriptingVNode && c.props['id'] != null
                  ? c.props['id'].toString()
                  : 'child-${items.length}');
          items.add(
            ScriptingReorderableItem(
              itemKey: keyStr,
              child: _renderChild(c, fg: fg),
            ),
          );
        }
      }

      collect(node.children);
    }

    return ScriptingReorderableList(
      items: items,
      showDragHandle: showDragHandle,
      spacing: spacing,
      shrinkWrap: shrinkWrap,
      surfaceItems: surfaceItems,
      onReorder: onReorderCb != null
          ? (oldIdx, newIdx) => _fire(onReorderCb, [oldIdx, newIdx])
          : null,
    );
  }

  Widget _buildFloatingActionBar(
    BuildContext context,
    GrassBagTokens t,
    Color? fg,
  ) {
    final primaryLabel =
        (props['primaryLabel'] ?? props['title'] ?? props['actionLabel'])
            ?.toString();
    final primaryIconRaw =
        (props['primaryIcon'] ?? props['icon'] ?? props['systemImage'])
            ?.toString();
    final onPrimary = _callbackProp(['onPrimary', 'onAction', 'action']);
    final secondaryLabel = props['secondaryLabel']?.toString();
    final secondaryIconRaw = props['secondaryIcon']?.toString();
    final onSecondary = _callbackProp(['onSecondary']);
    final leadingText =
        (props['leadingText'] ?? props['subtitle'] ?? props['statusText'])
            ?.toString();

    final parsedActions = <ScriptingFloatingBarAction>[];
    final rawActions = _unwrapProp(props['actions']);
    if (rawActions is List) {
      for (final raw in rawActions) {
        if (raw is! Map) continue;
        final label = (raw['label'] ?? raw['title'])?.toString();
        final iconRaw = (raw['icon'] ?? raw['systemImage'])?.toString();
        final cb = raw['onAction'] ?? raw['action'] ?? raw['onPress'];
        parsedActions.add(
          ScriptingFloatingBarAction(
            label: label,
            icon: iconRaw != null && iconRaw.trim().isNotEmpty
                ? GrassBagUiAdapter.resolveIcon(iconRaw)
                : null,
            destructive: _asBool(raw['destructive']),
            enabled: !_asBool(raw['disabled']),
            onTap: cb != null ? () => _fire(cb) : null,
          ),
        );
      }
    }

    final customChildren = <Widget>[
      for (final c in node.children)
        if (c != null && c is! bool) _renderChild(c, fg: fg),
    ];

    return ScriptingFloatingActionBar(
      primaryLabel: primaryLabel,
      primaryIcon: primaryIconRaw != null && primaryIconRaw.trim().isNotEmpty
          ? GrassBagUiAdapter.resolveIcon(primaryIconRaw)
          : null,
      onPrimary: onPrimary != null ? () => _fire(onPrimary) : null,
      primaryLoading: _asBool(props['primaryLoading'] ?? props['loading']),
      primaryDisabled: _asBool(props['primaryDisabled'] ?? props['disabled']),
      secondaryLabel: secondaryLabel,
      secondaryIcon:
          secondaryIconRaw != null && secondaryIconRaw.trim().isNotEmpty
              ? GrassBagUiAdapter.resolveIcon(secondaryIconRaw)
              : null,
      onSecondary: onSecondary != null ? () => _fire(onSecondary) : null,
      leadingText: leadingText,
      actions: parsedActions,
      tier: tier,
      respectSafeArea: _asBool(props['safeArea'] ?? props['respectSafeArea']),
      children: customChildren,
    );
  }

  Widget _buildMediaCard(
    BuildContext context,
    GrassBagTokens t,
    Color? fg,
  ) {
    final iosStyle = GrassBagIos27Style.of(context);
    final title = (props['title'] ?? '').toString();
    final subtitle = (props['subtitle'] ?? props['description'])?.toString();
    final eyebrow = (props['eyebrow'] ?? props['category'])?.toString();
    final badge = props['badge']?.toString();
    final duration = props['duration']?.toString();
    final meta = (props['meta'] ?? props['footerText'])?.toString();
    final iconRaw =
        (props['icon'] ?? props['systemImage'] ?? 'music.note').toString();
    final imageUrl =
        (props['imageUrl'] ?? props['coverUrl'] ?? props['artwork'])?.toString();
    final accent = _resolveAccentOverride(
      props['accentColor'] ?? props['accent'] ?? props['tint'] ?? props['color'],
      t,
      iosStyle,
    );
    final layout = (props['layout'] ?? '').toString().trim().toLowerCase();
    final compact = _asBool(props['compact']) || layout == 'horizontal';
    final onTap = _callbackProp(['onTap', 'onPress', 'action']);
    final onPlay = _callbackProp(['onPlay', 'onTogglePlay']);
    final validKids = [
      for (final c in node.children)
        if (c != null && c is! bool) c,
    ];
    final footerWidget = validKids.isEmpty
        ? null
        : (validKids.length == 1
            ? _renderChild(validKids.first, fg: fg)
            : _buildHStack(context, t, fg: fg));

    return ScriptingMediaCard(
      title: title,
      subtitle: subtitle,
      eyebrow: eyebrow,
      badge: badge,
      duration: duration,
      meta: meta,
      icon: GrassBagUiAdapter.resolveIcon(iconRaw),
      imageUrl: imageUrl,
      accentColor: accent,
      aspectRatio: _asDouble(props['aspectRatio']) ?? (16.0 / 9.0),
      progress: _asDouble(props['progress']),
      compact: compact,
      playable: _asBool(props['playable']) || onPlay != null,
      isPlaying: _asBool(props['isPlaying'] ?? props['playing']),
      onTap: onTap != null ? () => _fire(onTap) : null,
      onPlay: onPlay != null ? () => _fire(onPlay) : null,
      footer: footerWidget,
    );
  }

  Widget _buildAudioPlayerBar(BuildContext context, GrassBagTokens t) {
    final iosStyle = GrassBagIos27Style.of(context);
    final title = (props['title'] ?? '正在播放').toString();
    final subtitle = (props['subtitle'] ?? props['artist'])?.toString();
    final iconRaw =
        (props['icon'] ?? props['systemImage'] ?? 'waveform').toString();
    final isPlaying = _asBool(props['isPlaying'] ?? props['playing']);
    final progress = _asDouble(props['progress']) ?? 0.0;
    final currentSeconds = _asDouble(props['currentSeconds'] ?? props['position']);
    final durationSeconds = _asDouble(props['durationSeconds'] ?? props['duration']);
    final accent = _resolveAccentOverride(
      props['accentColor'] ?? props['accent'] ?? props['tint'] ?? props['color'],
      t,
      iosStyle,
    );
    final onToggle =
        _callbackProp(['onTogglePlay', 'onPlayPause', 'onPlay', 'onPause']);
    final onSeek = _callbackProp(['onSeek', 'onChanged']);
    final onPrev = _callbackProp(['onPrevious', 'onPrev']);
    final onNext = _callbackProp(['onNext']);

    return ScriptingAudioPlayerBar(
      title: title,
      subtitle: subtitle,
      icon: GrassBagUiAdapter.resolveIcon(iconRaw),
      isPlaying: isPlaying,
      progress: progress,
      currentSeconds: currentSeconds,
      durationSeconds: durationSeconds,
      currentLabel: props['currentLabel']?.toString(),
      durationLabel: props['durationLabel']?.toString(),
      accentColor: accent,
      onTogglePlay: onToggle != null ? () => _fire(onToggle, [!isPlaying]) : null,
      onSeek: onSeek != null
          ? (ratio) => _fire(onSeek, [
                ratio,
                if (durationSeconds != null && durationSeconds > 0)
                  ratio * durationSeconds,
              ])
          : null,
      onPrevious: onPrev != null ? () => _fire(onPrev) : null,
      onNext: onNext != null ? () => _fire(onNext) : null,
      useBackdropFilter:
          _asBool(props['useBackdropFilter'] ?? props['floating'], fallback: true),
      tier: tier,
    );
  }

  Widget _buildToastBanner(BuildContext context, GrassBagTokens t) {
    final message =
        (props['message'] ?? props['title'] ?? props['text'] ?? _collectText(node.children))
            .toString();
    final subtitle = (props['subtitle'] ?? props['description'])?.toString();
    final tone = ScriptingToastTone.parse(
      props['tone'] ?? props['variant'] ?? props['type'],
    );
    final iconRaw = (props['icon'] ?? props['systemImage'])?.toString();
    final actionLabel = props['actionLabel']?.toString();
    final onAction = _callbackProp(['onAction', 'action']);
    final onDismiss = _callbackProp(['onDismiss']);
    final visible = props.containsKey('visible')
        ? _unwrapBoolProp(props['visible'])
        : (props.containsKey('isPresented')
            ? _unwrapBoolProp(props['isPresented'])
            : true);

    return ScriptingToastBanner(
      message: message,
      subtitle: subtitle,
      tone: tone,
      icon: iconRaw != null && iconRaw.trim().isNotEmpty
          ? GrassBagUiAdapter.resolveIcon(iconRaw)
          : null,
      actionLabel: actionLabel,
      onAction: onAction != null ? () => _fire(onAction) : null,
      dismissible: _asBool(props['dismissible']) || onDismiss != null,
      onDismiss: onDismiss != null ? () => _fire(onDismiss) : null,
      visible: visible,
      respectSafeArea: _asBool(props['safeArea'] ?? props['respectSafeArea']),
      tier: tier,
    );
  }

  Widget _buildSkeleton(BuildContext context, GrassBagTokens t) {
    final variant =
        ScriptingSkeletonVariant.parse(props['variant'] ?? props['shape']);
    final rawLines = props['lines'] ?? props['count'];
    final lines = rawLines is num && rawLines.isFinite ? rawLines.toInt() : 1;
    return ScriptingSkeleton(
      variant: variant,
      width: _asDouble(props['width']),
      height: _asDouble(props['height']),
      borderRadius: _asDouble(props['borderRadius'] ?? props['radius']),
      lines: lines,
      spacing: _asDouble(props['spacing']) ?? 8.0,
    );
  }

  Widget _buildWebView(BuildContext context, GbUiRenderBackend backend) {
    final ctrlObj = props['controller'];
    if (ctrlObj is Map && ctrlObj['__gb_webview_session__'] is GbScriptingWebViewSession) {
      final session = ctrlObj['__gb_webview_session__'] as GbScriptingWebViewSession;
      return GbScriptingWebViewPane(
        session: session,
        height: _asDouble(props['height']) ?? 360.0,
      );
    }
    final url = props['url']?.toString().trim() ?? '';
    final html = props['html']?.toString() ?? _collectText(node.children);
    final isUrl = url.startsWith('http://') || url.startsWith('https://');
    return backend.buildWebView(
      context,
      htmlOrUrl: isUrl ? url : html,
      height: _asDouble(props['height']) ?? 280.0,
      isUrl: isUrl,
    );
  }

  Widget _buildChart(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    var kind = (props['kind'] ?? props['type'] ?? '').toString().toLowerCase();
    if (kind.isEmpty) {
      kind = switch (node.tag) {
        'BarChart' || 'BarStackChart' || 'Bar1DChart' || 'BarGanttChart' || 'RectChart' || 'RectAreaChart' || 'HeatMapChart' => 'bar',
        'LineChart' || 'LineCategoryChart' || 'LinePlot' || 'RuleChart' || 'RuleLineForLabelChart' => 'line',
        'AreaChart' || 'AreaStackChart' || 'AreaPlot' || 'RangeAreaChart' => 'area',
        'PieChart' => 'pie',
        'DonutChart' => 'donut',
        'PointChart' || 'PointCategoryChart' || 'Point1DChart' => 'point',
        _ => '',
      };
    }
    final data = <GbChartDatum>[];
    double? ruleValue = _asDouble(props['ruleValue']);
    String? ruleLabel = props['ruleLabel']?.toString();

    // 1. Direct `data` prop
    final rawData = props['data'];
    if (rawData is List) {
      for (final item in rawData) {
        if (item is Map) {
          data.add(
            GbChartDatum(
              label: (item['label'] ?? item['x'] ?? item['name'] ?? '').toString(),
              value: _asDouble(item['value'] ?? item['y']) ?? 0.0,
              color: GrassBagUiAdapter.resolveColor(item['color'], t),
            ),
          );
        }
      }
    }

    // 2. SwiftUI / Scripting Charts marks: <BarMark>, <LineMark>, <AreaMark>, <SectorMark>, <PointMark>, <RuleMark>
    void collectMarks(List<Object?> children) {
      for (final c in children) {
        if (c is! ScriptingVNode) continue;
        if (c.tag == 'RuleMark') {
          ruleValue = _asDouble(c.props['y'] ?? c.props['value'] ?? c.props['yStart']) ?? ruleValue;
          ruleLabel = (c.props['label'] ?? c.props['title'] ?? ruleLabel)?.toString();
        } else if (c.tag == 'BarMark' ||
            c.tag == 'LineMark' ||
            c.tag == 'AreaMark' ||
            c.tag == 'SectorMark' ||
            c.tag == 'PointMark') {
          if (kind.isEmpty) {
            kind = switch (c.tag) {
              'LineMark' => 'line',
              'AreaMark' => 'area',
              'SectorMark' => 'donut',
              'PointMark' => 'point',
              _ => 'bar',
            };
          }
          data.add(
            GbChartDatum(
              label: (c.props['label'] ?? c.props['x'] ?? c.props['category'] ?? '').toString(),
              value: _asDouble(c.props['value'] ?? c.props['y'] ?? c.props['angle']) ?? 0.0,
              color: GrassBagUiAdapter.resolveColor(
                c.props['color'] ?? c.props['foregroundStyle'],
                t,
              ),
            ),
          );
        } else if (c.children.isNotEmpty) {
          collectMarks(c.children);
        }
      }
    }

    if (data.isEmpty || ruleValue == null) collectMarks(node.children);

    return backend.buildChart(
      context,
      data: data,
      kind: kind.isNotEmpty ? kind : 'bar',
      title: props['title']?.toString(),
      height: _asDouble(props['height']) ?? 176.0,
      accent: GrassBagUiAdapter.resolveColor(props['tint'] ?? props['color'], t),
      ruleValue: ruleValue,
      ruleLabel: ruleLabel,
    );
  }

  Widget _buildCanvas(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final w = _asDouble(props['width']);
    final h = _asDouble(props['height']) ?? 180.0;
    final bg = GrassBagUiAdapter.resolveColor(props['backgroundColor'], t);
    final radius = _asDouble(props['cornerRadius']) ?? 16.0;
    final drawFn = _callbackProp(['draw', 'onDraw', 'render']);

    if (drawFn is ScriptingCallable) {
      return LayoutBuilder(
        builder: (_, box) {
          final resolvedW = w ?? (box.maxWidth.isFinite ? box.maxWidth : 320.0);
          final recorded = <Map<String, dynamic>>[];
          final ctxObj = _createCanvasRecorder(recorded);
          try {
            drawFn.callSync([
              ctxObj,
              <String, Object?>{'width': resolvedW, 'height': h},
            ]);
          } catch (_) {
            // Render any commands recorded before error cleanly
          }
          return backend.buildCanvas(
            context,
            commands: recorded,
            width: w,
            height: h,
            backgroundColor: bg,
            cornerRadius: radius,
          );
        },
      );
    }

    final rawCmds = props['commands'];
    final cmds = <Map<String, dynamic>>[
      if (rawCmds is List)
        for (final c in rawCmds)
          if (c is Map) Map<String, dynamic>.from(c),
    ];
    return backend.buildCanvas(
      context,
      commands: cmds,
      width: w,
      height: h,
      backgroundColor: bg,
      cornerRadius: radius,
    );
  }

  Map<String, Object?> _createCanvasRecorder(List<Map<String, dynamic>> out) {
    ScriptingHostFunction rec(String op, List<String> paramNames) {
      return ScriptingHostFunction.sync((args) {
        final cmd = <String, dynamic>{'op': op};
        for (var i = 0; i < paramNames.length && i < args.length; i++) {
          cmd[paramNames[i]] = args[i];
        }
        out.add(cmd);
        return null;
      });
    }

    return <String, Object?>{
      'setFill': rec('setFill', ['color']),
      'setStroke': rec('setStroke', ['color']),
      'setLineWidth': rec('setLineWidth', ['width']),
      'setAlpha': rec('setAlpha', ['alpha']),
      'clear': rec('clear', ['color']),
      'fillRect': rec('fillRect', ['x', 'y', 'w', 'h', 'color']),
      'strokeRect': rec('strokeRect', ['x', 'y', 'w', 'h', 'color', 'lineWidth']),
      'fillRoundedRect': rec('fillRoundedRect', ['x', 'y', 'w', 'h', 'radius', 'color']),
      'strokeRoundedRect': rec('strokeRoundedRect', ['x', 'y', 'w', 'h', 'radius', 'color', 'lineWidth']),
      'fillCircle': rec('fillCircle', ['cx', 'cy', 'r', 'color']),
      'strokeCircle': rec('strokeCircle', ['cx', 'cy', 'r', 'color', 'lineWidth']),
      'drawLine': rec('drawLine', ['x1', 'y1', 'x2', 'y2', 'color', 'lineWidth']),
      'drawArc': rec('drawArc', ['cx', 'cy', 'r', 'startAngle', 'sweepAngle', 'fill', 'color']),
      'beginPath': rec('beginPath', const []),
      'moveTo': rec('moveTo', ['x', 'y']),
      'lineTo': rec('lineTo', ['x', 'y']),
      'quadTo': rec('quadTo', ['cx', 'cy', 'x', 'y']),
      'closePath': rec('closePath', const []),
      'fillPath': rec('fillPath', ['color']),
      'strokePath': rec('strokePath', ['color', 'lineWidth']),
      'drawText': rec('drawText', ['text', 'x', 'y', 'fontSize', 'color', 'bold']),
    };
  }

  Widget _buildTable(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final columns = <GbTableColumn>[];
    final rawCols = props['columns'];
    if (rawCols is List) {
      for (final c in rawCols) {
        if (c is Map) {
          final alignStr = (c['align'] ?? '').toString().toLowerCase();
          columns.add(
            GbTableColumn(
              key: (c['key'] ?? c['field'] ?? c['title'] ?? '').toString(),
              title: (c['title'] ?? c['label'] ?? c['key'] ?? '').toString(),
              width: _asDouble(c['width']),
              align: switch (alignStr) {
                'right' || 'trailing' => TextAlign.right,
                'center' => TextAlign.center,
                _ => TextAlign.left,
              },
            ),
          );
        } else {
          final s = c.toString();
          columns.add(GbTableColumn(key: s, title: s));
        }
      }
    }
    final rows = <Map<String, Object?>>[];
    final rawRows = props['rows'] ?? props['data'];
    if (rawRows is List) {
      for (final r in rawRows) {
        if (r is Map) {
          rows.add(r.map((k, v) => MapEntry(k.toString(), v)));
        }
      }
    }
    final onRowTap = _callbackProp(['onRowTap', 'onSelect', 'onRowPress']);
    return backend.buildDataTable(
      context,
      columns: columns,
      rows: rows,
      sortable: props['sortable'] != false,
      striped: props['striped'] != false,
      emptyText: (props['emptyText'] ?? '暂无数据').toString(),
      onRowTap: onRowTap != null ? (row, idx) => _fire(onRowTap, [row, idx]) : null,
    );
  }

  Widget _buildLiveActivity(
    BuildContext context,
    GrassBagTokens t,
    GbUiRenderBackend backend,
    Color? fg,
  ) {
    // Official Scripting JSX LiveActivityUI: supports `content`, `compactLeading`,
    // `compactTrailing`, `minimal`, `expandedLeading/Trailing/Center/Bottom` props or child tags!
    ScriptingVNode? propNode(String key) => props[key] is ScriptingVNode ? props[key] as ScriptingVNode : null;
    ScriptingVNode? childByTag(String tag) {
      for (final c in node.children) {
        if (c is ScriptingVNode && c.tag == tag) return c;
      }
      return null;
    }

    final compactLeading = propNode('compactLeading') ?? childByTag('LiveActivityUICompactLeading');
    final compactTrailing = propNode('compactTrailing') ?? childByTag('LiveActivityUICompactTrailing');
    final expLeading = propNode('expandedLeading') ?? childByTag('LiveActivityUIExpandedLeading');
    final expCenter = propNode('expandedCenter') ?? childByTag('LiveActivityUIExpandedCenter');
    final expTrailing = propNode('expandedTrailing') ?? childByTag('LiveActivityUIExpandedTrailing');
    final expBottom = propNode('expandedBottom') ?? childByTag('LiveActivityUIExpandedBottom');
    final contentNode = propNode('content');
    final hasCustomJsx = compactLeading != null ||
        compactTrailing != null ||
        expLeading != null ||
        expCenter != null ||
        expTrailing != null ||
        expBottom != null ||
        contentNode != null ||
        node.children.any((c) => c is ScriptingVNode);

    if (hasCustomJsx) {
      final lockScreenChildren = <Widget>[
        if (contentNode != null) _renderChild(contentNode, fg: fg),
        for (final c in node.children)
          if (c is ScriptingVNode && !c.tag.startsWith('LiveActivityUI'))
            _renderChild(c, fg: fg),
      ];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (compactLeading != null ||
              compactTrailing != null ||
              expLeading != null ||
              expCenter != null ||
              expTrailing != null ||
              expBottom != null)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: t.isDark ? t.bgSolid : t.text,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      if (expLeading != null)
                        _renderChild(expLeading, fg: Colors.white, inHorizontal: true)
                      else if (compactLeading != null)
                        _renderChild(compactLeading, fg: Colors.white, inHorizontal: true),
                      if (expCenter != null) ...[
                        const SizedBox(width: 8),
                        Expanded(
                          child: Center(
                            child: _renderChild(expCenter, fg: Colors.white, inHorizontal: true),
                          ),
                        ),
                      ] else
                        const Spacer(),
                      if (expTrailing != null)
                        _renderChild(expTrailing, fg: Colors.white, inHorizontal: true)
                      else if (compactTrailing != null)
                        _renderChild(compactTrailing, fg: Colors.white, inHorizontal: true),
                    ],
                  ),
                  if (expBottom != null) ...[
                    const SizedBox(height: 8),
                    _renderChild(expBottom, fg: Colors.white),
                  ],
                ],
              ),
            ),
          if (lockScreenChildren.isNotEmpty) ...[
            if (compactLeading != null || expLeading != null || expCenter != null)
              const SizedBox(height: 8),
            GrassBagFresnelGlassSurface(
              borderRadius: 20,
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: lockScreenChildren,
              ),
            ),
          ],
        ],
      );
    }

    final iconName = (props['systemImage'] ?? props['icon'] ?? 'sparkles').toString();
    return backend.buildLiveActivity(
      context,
      title: (props['title'] ?? '实时活动').toString(),
      subtitle: props['subtitle']?.toString(),
      leadingText: (props['leading'] ?? props['leadingText'])?.toString(),
      trailingText: (props['trailing'] ?? props['trailingText'])?.toString(),
      badge: props['badge']?.toString(),
      progress: _asDouble(props['progress']),
      accent: GrassBagUiAdapter.resolveColor(props['tint'] ?? props['color'] ?? props['accent'], t),
      icon: GrassBagUiAdapter.resolveIcon(iconName),
      compact: _asBool(props['compact']),
    );
  }

  Widget _buildWidgetPreview(BuildContext context, GrassBagTokens t, Color? fg) {
    final family = (props['family'] ?? 'systemMedium').toString().toLowerCase();
    final title = props['title']?.toString();
    final (double w, double h) = switch (family) {
      'small' || 'systemsmall' => (166.0, 166.0),
      'large' || 'systemlarge' => (336.0, 316.0),
      _ => (336.0, 166.0),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (title != null && title.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Text(
              title,
              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.text3),
            ),
          ),
        Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: w, minHeight: h),
            child: GrassBagFresnelGlassSurface(
              borderRadius: 24,
              padding: const EdgeInsets.all(14),
              child: _buildVStack(context, t, spacing: 8, fg: fg),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildRatingStars(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final val = (_asDouble(props['value'] ?? props['rating']) ?? 0).round();
    final max = (_asDouble(props['max']) ?? 5).round();
    final cb = _callbackProp(['onChanged', 'onChange']);
    return backend.buildRatingStars(
      context,
      value: val,
      max: max,
      size: _asDouble(props['size']) ?? 24.0,
      color: GrassBagUiAdapter.resolveColor(props['tint'] ?? props['color'], t),
      onChanged: cb != null ? (next) => _fire(cb, [next]) : null,
    );
  }

  Gradient? _parseGradientMap(Object? raw, GrassBagTokens t) {
    if (raw is! Map) return null;
    final cols = <Color>[];
    List<double>? stops;
    if (raw['stops'] is List) {
      final rawStops = raw['stops'] as List;
      stops = <double>[];
      for (final item in rawStops) {
        if (item is Map) {
          final col = GrassBagUiAdapter.resolveColor(item['color'], t);
          if (col != null) {
            cols.add(col);
            final loc = _asDouble(item['location']) ?? (cols.length - 1) / math.max(1, rawStops.length - 1);
            stops.add(loc.clamp(0.0, 1.0));
          }
        }
      }
    } else if (raw['colors'] is List) {
      for (final c in raw['colors'] as List) {
        final resolved = GrassBagUiAdapter.resolveColor(c, t);
        if (resolved != null) cols.add(resolved);
      }
    }
    if (cols.isEmpty) return null;
    return GbGradientBox.buildGradient(
      colors: cols,
      stops: (stops != null && stops.length == cols.length) ? stops : null,
      kind: (raw['type'] ?? raw['kind'] ?? 'linear').toString(),
      begin: GbGradientBox.parseUnitPoint(raw['startPoint'], fallback: Alignment.topCenter),
      end: GbGradientBox.parseUnitPoint(raw['endPoint'], fallback: Alignment.bottomCenter),
    );
  }

  ({double? radius, bool isPill, bool isCircle}) _parseShapeSpec(Object? shape) {
    if (shape == null) return (radius: null, isPill: false, isCircle: false);
    if (shape is String) {
      return switch (shape.trim().toLowerCase()) {
        'capsule' => (radius: 999.0, isPill: true, isCircle: false),
        'circle' => (radius: 999.0, isPill: false, isCircle: true),
        'rect' || 'rectangle' => (radius: 0.0, isPill: false, isCircle: false),
        'roundedrectangle' => (radius: 14.0, isPill: false, isCircle: false),
        _ => (radius: null, isPill: false, isCircle: false),
      };
    }
    if (shape is Map) {
      final type = (shape['type'] ?? '').toString().trim().toLowerCase();
      if (type == 'capsule') return (radius: 999.0, isPill: true, isCircle: false);
      if (type == 'circle') return (radius: 999.0, isPill: false, isCircle: true);
      final cr = _asDouble(shape['cornerRadius']) ??
          (shape['cornerSize'] is Map ? _asDouble((shape['cornerSize'] as Map)['width']) : null);
      if (cr != null) return (radius: cr, isPill: false, isCircle: false);
      if (type == 'rect' || type == 'roundedrectangle') {
        return (radius: 14.0, isPill: false, isCircle: false);
      }
    }
    return (radius: null, isPill: false, isCircle: false);
  }

  Widget _buildShape(
    BuildContext context,
    GrassBagTokens t,
    GbUiRenderBackend backend,
    Color? fg,
  ) {
    final kind = switch (node.tag) {
      'Circle' => 'circle',
      'Capsule' => 'capsule',
      'Ellipse' => 'ellipse',
      'RoundedRectangle' => 'rounded_rectangle',
      _ => 'rectangle',
    };
    final rawFill = props['fill'] ?? props['color'];
    final grad = _parseGradientMap(rawFill, t);
    final fill = grad == null ? (GrassBagUiAdapter.resolveColor(rawFill, t) ?? fg) : null;
    final stroke = GrassBagUiAdapter.resolveColor(props['stroke'], t);
    final cornerRad = _asDouble(props['cornerRadius']) ??
        (props['cornerSize'] is Map ? _asDouble((props['cornerSize'] as Map)['width']) : null) ??
        12.0;
    return GbVectorShape(
      kind: kind,
      width: _asDouble(props['width']),
      height: _asDouble(props['height']),
      cornerRadius: cornerRad,
      fillColor: fill,
      fillGradient: grad,
      strokeColor: stroke,
      strokeWidth: _asDouble(props['strokeWidth']) ?? (stroke != null ? 1.5 : 0.0),
      child: node.children.isNotEmpty ? _buildVStack(context, t, spacing: 4) : null,
    );
  }

  // ---------------------------------------------------------------------------
  // GrassBag Flagship Extended Components
  // ---------------------------------------------------------------------------

  Widget _buildHeroCard(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final iosStyle = GrassBagIos27Style.of(context);
    final title = (props['title'] ?? '').toString();
    final subtitle = (props['subtitle'] ?? '').toString();
    final badge = props['badge']?.toString();
    final iconName = (props['icon'] ?? props['systemImage'] ?? 'sparkles').toString();
    final tone = _asTone(props['tone'], fallback: GbSemanticTone.accent);
    final accent = switch (tone) {
      GbSemanticTone.ok => iosStyle.ok,
      GbSemanticTone.warn => iosStyle.warn,
      GbSemanticTone.error => iosStyle.error,
      _ => iosStyle.primary,
    };

    return GrassBagNeutralGlassCard(
      borderRadius: iosStyle.scaleRadius(22.0),
      padding: const EdgeInsets.all(16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          GrassBagFrostedIconBadge(
            icon: GrassBagUiAdapter.resolveIcon(iconName),
            accent: accent,
            size: 44,
            iconSize: 21,
          ),
          const SizedBox(width: 13),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: iosStyle.textStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.25,
                          color: iosStyle.text,
                        ),
                      ),
                    ),
                    if (badge != null && badge.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      backend.buildBadge(context, label: badge, tone: tone),
                    ],
                  ],
                ),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: iosStyle.textStyle(
                      fontSize: 12.8,
                      height: 1.42,
                      color: iosStyle.textSecondary,
                    ),
                  ),
                ],
                if (node.children.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  _buildVStack(context, t, spacing: 8),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMetricCard(
    BuildContext context,
    GrassBagTokens t,
    GbUiRenderBackend backend,
  ) {
    final label = (props['label'] ?? props['title'] ?? '').toString();
    final value = (props['value'] ?? _collectText(node.children)).toString();
    final delta = props['delta']?.toString() ?? props['hint']?.toString();
    final tone = _asTone(props['tone'], fallback: GbSemanticTone.accent);
    final iconName = (props['icon'] ?? props['systemImage'])?.toString();
    if (iconName == null || iconName.trim().isEmpty) {
      return backend.buildMetric(
        context,
        label: label,
        value: value,
        delta: delta,
        tone: tone,
      );
    }

    final iosStyle = GrassBagIos27Style.of(context);
    final accent = switch (tone) {
      GbSemanticTone.ok => iosStyle.ok,
      GbSemanticTone.warn => iosStyle.warn,
      GbSemanticTone.error => iosStyle.error,
      _ => iosStyle.primary,
    };
    final valueColor = (tone == GbSemanticTone.neutral || tone == GbSemanticTone.muted)
        ? iosStyle.text
        : (iosStyle.isDark ? Color.lerp(accent, Colors.white, 0.16)! : accent);

    return GrassBagNeutralGlassCard(
      borderRadius: iosStyle.scaleRadius(18.0),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              GrassBagFrostedIconBadge(
                icon: GrassBagUiAdapter.resolveIcon(iconName),
                accent: accent,
                size: 28,
                iconSize: 14,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: iosStyle.textStyle(
                    fontSize: 12.0,
                    fontWeight: FontWeight.w500,
                    color: iosStyle.textMuted,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: iosStyle.textStyle(
              fontSize: 19.0,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.35,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: valueColor,
            ),
          ),
          if (delta != null && delta.isNotEmpty) ...[
            const SizedBox(height: 5),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: ShapeDecoration(
                color: accent.withValues(alpha: iosStyle.isDark ? 0.18 : 0.11),
                shape: const StadiumBorder(),
              ),
              child: Text(
                delta,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: iosStyle.textStyle(
                  fontSize: 11.0,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: valueColor,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildBadge(BuildContext context, GbUiRenderBackend backend) {
    final label = (props['label'] ?? props['title'] ?? _collectText(node.children)).toString();
    final tone = _asTone(props['tone'], fallback: GbSemanticTone.accent);
    final showDot = _asBool(props['dot'] ?? props['showDot']);
    if (!showDot) {
      return backend.buildBadge(context, label: label, tone: tone);
    }
    final iosStyle = GrassBagIos27Style.of(context);
    final dotColor = switch (tone) {
      GbSemanticTone.ok => iosStyle.ok,
      GbSemanticTone.warn => iosStyle.warn,
      GbSemanticTone.error => iosStyle.error,
      GbSemanticTone.muted || GbSemanticTone.neutral => iosStyle.textMuted,
      GbSemanticTone.accent => iosStyle.primary,
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: ShapeDecoration(
        color: dotColor.withValues(alpha: iosStyle.isDark ? 0.16 : 0.10),
        shape: StadiumBorder(
          side: BorderSide(
            color: dotColor.withValues(alpha: iosStyle.isDark ? 0.28 : 0.18),
            width: iosStyle.borderWidth,
          ),
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Text(
            label,
            style: iosStyle.textStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: iosStyle.isDark
                  ? Color.lerp(dotColor, Colors.white, 0.22)!
                  : dotColor,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSingleChip(BuildContext context, GrassBagTokens t) {
    final iosStyle = GrassBagIos27Style.of(context);
    final label = (props['label'] ?? props['title'] ?? _collectText(node.children)).toString().trim();
    final selected = _asBool(props['selected'] ?? props['active']);
    final iconName = (props['systemImage'] ?? props['icon'])?.toString();
    final cb = _callbackProp(['onTap', 'onPress', 'onSelected', 'action']);
    final radius = iosStyle.controlRadius();
    final isCapsule = radius >= 900.0;

    final bg = selected
        ? iosStyle.primary
        : (iosStyle.surfaceStyle == MiniAppSurfaceStyle.outlined
            ? iosStyle.surfaceSolid
            : (iosStyle.surfaceStyle == MiniAppSurfaceStyle.solid
                ? iosStyle.surfaceSecondary
                : (iosStyle.isDark
                    ? Colors.white.withValues(alpha: 0.09)
                    : Colors.white.withValues(alpha: 0.74))));
    final fg = selected ? iosStyle.onPrimary : iosStyle.textSecondary;
    final side = selected
        ? BorderSide.none
        : BorderSide(color: iosStyle.border, width: iosStyle.borderWidth);

    final shellTheme = resolveMiniAppShellTheme(context, tier: tier);
    final floatingTier = resolveMiniAppFloatingGlassTier(shellTheme, tier: tier);
    final useGlassChip = floatingTier != GrassBagGlassTier.solid &&
        !iosStyle.highContrast &&
        !iosStyle.reduceTransparency;

    final chipContent = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (iconName != null && iconName.isNotEmpty) ...[
          Icon(GrassBagUiAdapter.resolveIcon(iconName), size: 13.5, color: fg),
          const SizedBox(width: 5),
        ],
        Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: iosStyle.textStyle(
            fontSize: 12.2,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: fg,
          ),
        ),
      ],
    );

    if (useGlassChip) {
      if (cb != null) {
        return Semantics(
          button: true,
          selected: selected,
          label: label,
          child: GrassBagGlassPillButton(
            tier: floatingTier,
            height: 32.0,
            borderRadius: isCapsule ? 999.0 : radius,
            clearGlass: false,
            prominent: selected,
            tintColor: selected ? iosStyle.primary : null,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            onTap: () => _fire(cb),
            child: chipContent,
          ),
        );
      }
      return GrassBagGlass(
        tier: floatingTier,
        borderRadius: isCapsule ? 999.0 : radius,
        clearGlass: false,
        tintColor: selected ? iosStyle.primary : null,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6.5),
        clipBehavior: Clip.antiAlias,
        child: chipContent,
      );
    }

    final chip = AnimatedContainer(
      duration: iosStyle.reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6.5),
      decoration: ShapeDecoration(
        color: bg,
        shape: isCapsule
            ? StadiumBorder(side: side)
            : RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(radius),
                side: side,
              ),
      ),
      child: chipContent,
    );
    if (cb == null) return chip;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GrassBagSpringTap(
        haptic: true,
        pressedScale: 0.96,
        onTap: () => _fire(cb),
        child: chip,
      ),
    );
  }

  Widget _buildSparkline(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final raw = props['values'] ?? props['data'];
    final vals = raw is List
        ? [for (final v in raw) _asDouble(v) ?? 0.0]
        : const <double>[];
    return backend.buildSparkline(
      context,
      values: vals,
      color: GrassBagUiAdapter.resolveColor(props['color'] ?? props['tint'], t),
      height: _asDouble(props['height']) ?? 48.0,
      filled: _asBool(props['filled'], fallback: true),
    );
  }

  Widget _buildTimeline(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final raw = props['entries'] ?? props['items'];
    final entries = <GbTimelineEntry>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          entries.add(
            GbTimelineEntry(
              title: (item['title'] ?? '').toString(),
              subtitle: item['subtitle']?.toString(),
              timestamp: (item['timestamp'] ?? item['time'])?.toString(),
              completed: item['completed'] == true || item['active'] == true,
              color: GrassBagUiAdapter.resolveColor(item['color'], t),
            ),
          );
        }
      }
    }
    return backend.buildTimeline(context, entries: entries);
  }

  Widget _buildChips(BuildContext context, GbUiRenderBackend backend) {
    final rawOpts = props['options'];
    final options = rawOpts is List ? [for (final o in rawOpts) o.toString()] : const <String>[];
    final rawVal = props['value'] ?? props['selected'];
    final obs = _extractObservable(rawVal);
    final selected = (_unwrapProp(rawVal) ?? '').toString();
    final cb = _callbackProp(['onChanged', 'onChange', 'onSelected']);
    return backend.buildChipGroup(
      context,
      options: options,
      selected: selected,
      onSelected: (next) {
        obs?.setValue(next);
        if (cb != null) _fire(cb, [next]);
      },
    );
  }

  Widget _buildKvList(BuildContext context, GrassBagTokens t) {
    final raw = props['items'];
    if (raw is! List) return const SizedBox.shrink();
    final rows = <Widget>[];
    for (var i = 0; i < raw.length; i++) {
      final item = raw[i];
      if (item is! Map) continue;
      if (rows.isNotEmpty) {
        rows.add(Padding(
          padding: const EdgeInsets.symmetric(vertical: 7),
          child: Divider(height: 1, thickness: 0.6, color: t.sep),
        ));
      }
      rows.add(
        Row(
          children: [
            Text(
              (item['key'] ?? item['label'] ?? '').toString(),
              style: TextStyle(fontSize: 13, color: t.text2),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                (item['value'] ?? '').toString(),
                textAlign: TextAlign.right,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: t.text,
                ),
              ),
            ),
          ],
        ),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: rows,
    );
  }

  // ---------------------------------------------------------------------------
  // SwiftUI-Style View Modifiers Pipeline (Complete Scripting Parity)
  // ---------------------------------------------------------------------------

  Widget _applyModifiers(BuildContext context, GrassBagTokens t, Widget child) {
    var w = child;

    // 1. padding
    final pad = _parseEdgeInsets(props['padding']);
    if (pad != null) {
      w = Padding(padding: pad, child: w);
    }

    // 2. aspectRatio (MediaCard applies aspectRatio natively to its cover artwork)
    final arRaw = node.tag == 'MediaCard' ? null : props['aspectRatio'];
    if (arRaw is num && arRaw > 0) {
      w = AspectRatio(aspectRatio: arRaw.toDouble(), child: w);
    } else if (arRaw is Map) {
      final ratio = _asDouble(arRaw['ratio'] ?? arRaw['aspectRatio']);
      if (ratio != null && ratio > 0) {
        w = AspectRatio(aspectRatio: ratio, child: w);
      }
    }

    // 3. frame (SwiftUI semantics: explicit width/height/maxWidth=infinity defaults alignment to center!)
    final frame = props['frame'];
    if (frame is Map) {
      final width = _asDouble(frame['width']);
      final height = _asDouble(frame['height']);
      final minW = _asDouble(frame['minWidth']);
      final maxW = _asDouble(frame['maxWidth']);
      final minH = _asDouble(frame['minHeight']);
      final maxH = _asDouble(frame['maxHeight']);
      final hasAlign = frame['alignment'] != null;
      final align = hasAlign ? _parseAlignment(frame['alignment']) : Alignment.center;
      final expandW = maxW == double.infinity && !insideHorizontal;
      final expandH = maxH == double.infinity;

      if (width != null || height != null) {
        final safeW = (width != null && width.isFinite) ? width : null;
        final safeH = (height != null && height.isFinite) ? height : null;
        // SwiftUI `.frame(width: W, height: H)` allows content taller than H to lay out cleanly
        // without triggering a Flutter RenderFlex overflow assertion; clip neatly when height is fixed.
        final inner = (safeH != null &&
                const <String>{'VStack', 'LazyVStack', 'Group', 'ZStack', 'HStack', 'LazyHStack', 'WidgetPreview'}
                    .contains(node.tag))
            ? ClipRect(
                child: OverflowBox(
                  alignment: align,
                  minWidth: 0,
                  maxWidth: safeW ?? double.infinity,
                  minHeight: 0,
                  maxHeight: double.infinity,
                  child: w,
                ),
              )
            : Align(alignment: align, child: w);
        w = SizedBox(
          width: safeW,
          height: safeH,
          child: inner,
        );
      } else if (expandW || expandH) {
        final innerForExpand = w;
        w = LayoutBuilder(
          builder: (_, box) {
            final useW = expandW && box.hasBoundedWidth ? box.maxWidth : null;
            final useH = expandH && box.hasBoundedHeight ? box.maxHeight : null;
            Widget res = innerForExpand;
            if (minW != null ||
                minH != null ||
                (maxW != null && maxW.isFinite) ||
                (maxH != null && maxH.isFinite)) {
              res = ConstrainedBox(
                constraints: BoxConstraints(
                  minWidth: minW ?? 0,
                  maxWidth: (maxW != null && maxW.isFinite) ? maxW : double.infinity,
                  minHeight: minH ?? 0,
                  maxHeight: (maxH != null && maxH.isFinite) ? maxH : double.infinity,
                ),
                child: res,
              );
            }
            if (useW != null || useH != null) {
              return SizedBox(
                width: useW,
                height: useH,
                child: Align(alignment: align, child: res),
              );
            }
            return hasAlign ? Align(alignment: align, child: res) : res;
          },
        );
      } else if (minW != null || maxW != null || minH != null || maxH != null) {
        final hasFiniteMax = (maxW != null && maxW.isFinite) || (maxH != null && maxH.isFinite);
        w = ConstrainedBox(
          constraints: BoxConstraints(
            minWidth: minW ?? 0,
            maxWidth: (maxW != null && maxW.isFinite) ? maxW : double.infinity,
            minHeight: minH ?? 0,
            maxHeight: (maxH != null && maxH.isFinite) ? maxH : double.infinity,
          ),
          child: (hasAlign || (minW != null || minH != null))
              ? Align(
                  alignment: align,
                  widthFactor: hasFiniteMax ? null : 1.0,
                  heightFactor: hasFiniteMax ? null : 1.0,
                  child: w,
                )
              : w,
        );
      } else if (hasAlign) {
        w = Align(alignment: align, child: w);
      }
    }

    // 4. badge modifier (trailing iOS capsule pill; Tab & HeroCard & MediaCard & LiveActivityUI render badges natively)
    final badgeRaw = props['badge'];
    if (badgeRaw != null &&
        badgeRaw != false &&
        node.tag != 'Tab' &&
        node.tag != 'HeroCard' &&
        node.tag != 'MediaCard' &&
        node.tag != 'LiveActivityUI' &&
        badgeRaw.toString().trim().isNotEmpty) {
      final badgeLabel = badgeRaw.toString().trim();
      w = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(child: w),
          const SizedBox(width: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2.5),
            decoration: ShapeDecoration(
              color: t.err,
              shape: const StadiumBorder(),
            ),
            child: Text(
              badgeLabel,
              style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w700,
                fontFeatures: [FontFeature.tabularFigures()],
                color: Colors.white,
              ),
            ),
          ),
        ],
      );
    }

    // 5. glassEffect modifier (iOS 26 / Scripting Liquid Glass: `{ glass: UIGlass, shape }`)
    final glassRaw = props['glassEffect'];
    final cornerRadius = _resolveCornerRadius();
    if (glassRaw != null && glassRaw != false) {
      Color? glassTint;
      double glassRadius = cornerRadius ?? 18.0;
      bool glassPill = false;
      bool glassCircle = false;
      bool glassInteractive = false;
      if (glassRaw is Map) {
        final glassObj = glassRaw['glass'];
        if (glassObj is Map) {
          glassTint = GrassBagUiAdapter.resolveColor(glassObj['__tint__'] ?? glassObj['tint'], t);
          glassInteractive = glassObj['__interactive__'] == true;
        }
        glassTint ??= GrassBagUiAdapter.resolveColor(glassRaw['tint'] ?? glassRaw['color'], t);
        if (glassRaw['interactive'] == true) glassInteractive = true;
        final shapeSpec = _parseShapeSpec(glassRaw['shape']);
        if (shapeSpec.radius != null) glassRadius = shapeSpec.radius!;
        glassPill = shapeSpec.isPill;
        glassCircle = shapeSpec.isCircle;
        glassRadius = _asDouble(glassRaw['cornerRadius']) ?? glassRadius;
      }
      final effectiveTint =
          glassTint?.withValues(alpha: t.isDark ? 0.28 : 0.16);
      w = ScriptingIos27GlassSurface(
        tier: tier,
        borderRadius: BorderRadius.circular(glassRadius),
        isPill: glassPill,
        isCircle: glassCircle,
        clearGlass: true,
        interactiveGlow: glassInteractive,
        elevatedShadow: false,
        tintColor: effectiveTint,
        child: w,
      );
      if (glassInteractive) {
        w = GrassBagSpringTap(
          pressedScale: 0.97,
          onTap: () {},
          child: w,
        );
      }
    }

    // 6. background (Color | Material/Glass | Gradient Map | `{ style, shape }` | VNode | `{ alignment, content }`)
    // NOTE: Do NOT apply `listRowBackground` onto an outer `Section` wrapper (it belongs to rows, not headers/footers!).
    final bgRaw = props['background'] ?? (node.tag == 'Section' ? null : props['listRowBackground']);
    const materialKeywords = <String>{
      'glass',
      'material',
      'ultrathinmaterial',
      'thinmaterial',
      'regularmaterial',
      'thickmaterial',
      'ultrathickmaterial',
      'bar',
    };
    Object? bgStyleSource = bgRaw;
    var bgShape = (radius: cornerRadius, isPill: false, isCircle: false);
    if (bgRaw is Map &&
        bgRaw.containsKey('style') &&
        !bgRaw.containsKey('content') &&
        !bgRaw.containsKey('colors')) {
      bgStyleSource = bgRaw['style'];
      final parsedShape = _parseShapeSpec(bgRaw['shape']);
      if (parsedShape.radius != null || parsedShape.isPill || parsedShape.isCircle) {
        bgShape = parsedShape;
      }
    }

    final isMaterialBg = bgStyleSource is String &&
        materialKeywords.contains(bgStyleSource.trim().toLowerCase());
    final isUiGlassBg = bgStyleSource is Map && bgStyleSource['__gb_ui_glass__'] == true;
    Gradient? bgGradient;
    Color? bgColor;
    Widget? bgVNode;
    Alignment bgAlign = Alignment.center;

    if (bgRaw is ScriptingVNode) {
      bgVNode = _renderChild(bgRaw);
    } else if (bgRaw is Map && bgRaw['content'] is ScriptingVNode) {
      bgVNode = _renderChild(bgRaw['content']);
      if (bgRaw['alignment'] != null) bgAlign = _parseAlignment(bgRaw['alignment']);
    } else if (bgStyleSource is Map &&
        (bgStyleSource['colors'] is List || bgStyleSource['stops'] is List)) {
      bgGradient = _parseGradientMap(bgStyleSource, t);
    } else if (!isMaterialBg && !isUiGlassBg) {
      bgColor = bgStyleSource is String && bgStyleSource.toLowerCase() == 'card'
          ? t.card
          : GrassBagUiAdapter.resolveColor(bgStyleSource, t);
    }

    if (isMaterialBg || isUiGlassBg) {
      final matTint = isUiGlassBg
          ? GrassBagUiAdapter.resolveColor(bgStyleSource['__tint__'], t)
          : null;
      w = ScriptingIos27GlassSurface(
        tier: tier,
        borderRadius: BorderRadius.circular(bgShape.radius ?? 18.0),
        isPill: bgShape.isPill,
        isCircle: bgShape.isCircle,
        clearGlass: true,
        elevatedShadow: false,
        tintColor: matTint,
        child: w,
      );
    } else if (bgVNode != null) {
      w = Stack(
        alignment: bgAlign,
        children: [
          Positioned.fill(child: bgVNode),
          w,
        ],
      );
    }

    final borderRaw = props['border'];
    Color? borderColor;
    double borderWidth = 0;
    if (borderRaw is Map) {
      borderColor = GrassBagUiAdapter.resolveColor(borderRaw['color'], t) ?? t.sep;
      borderWidth = _asDouble(borderRaw['width']) ?? 1.0;
    } else if (borderRaw is String) {
      borderColor = GrassBagUiAdapter.resolveColor(borderRaw, t);
      borderWidth = borderColor != null ? 1.0 : 0.0;
    }
    final shadowRaw = props['shadow'];
    List<BoxShadow>? shadows;
    if (shadowRaw is Map) {
      shadows = [
        BoxShadow(
          color: GrassBagUiAdapter.resolveColor(shadowRaw['color'], t) ??
              Colors.black.withValues(alpha: 0.16),
          blurRadius: _asDouble(shadowRaw['radius']) ?? 10.0,
          offset: Offset(_asDouble(shadowRaw['x']) ?? 0, _asDouble(shadowRaw['y']) ?? 4),
        ),
      ];
    } else if (shadowRaw == true) {
      shadows = [
        BoxShadow(
          color: Colors.black.withValues(alpha: 0.14),
          blurRadius: 12,
          offset: const Offset(0, 4),
        ),
      ];
    }

    if (bgColor != null || bgGradient != null || borderWidth > 0 || shadows != null) {
      final decRadius = bgShape.radius ?? cornerRadius;
      w = DecoratedBox(
        decoration: BoxDecoration(
          color: bgGradient == null ? bgColor : null,
          gradient: bgGradient,
          shape: bgShape.isCircle ? BoxShape.circle : BoxShape.rectangle,
          borderRadius: bgShape.isCircle
              ? null
              : (decRadius != null && decRadius > 0 ? BorderRadius.circular(decRadius) : null),
          border: borderWidth > 0 && borderColor != null
              ? Border.all(color: borderColor, width: borderWidth)
              : null,
          boxShadow: shadows,
        ),
        child: w,
      );
    }

    // 7. overlay modifier (VNode or { alignment, content })
    final overlayRaw = props['overlay'];
    if (overlayRaw is ScriptingVNode) {
      w = Stack(
        alignment: Alignment.center,
        children: [w, _renderChild(overlayRaw)],
      );
    } else if (overlayRaw is Map && overlayRaw['content'] is ScriptingVNode) {
      w = Stack(
        alignment: _parseAlignment(overlayRaw['alignment']),
        children: [w, _renderChild(overlayRaw['content'])],
      );
    }

    final clipSpec = _parseShapeSpec(props['clipShape']);
    if (clipSpec.isCircle) {
      w = ClipOval(child: w);
    } else if (cornerRadius != null && cornerRadius > 0) {
      w = ClipRRect(borderRadius: BorderRadius.circular(cornerRadius), child: w);
    } else if (_asBool(props['clipped'])) {
      w = ClipRect(child: w);
    }

    // 8. blur
    final blurRaw = props['blur'];
    final blurRadius = blurRaw is num
        ? blurRaw.toDouble()
        : (blurRaw is Map ? _asDouble(blurRaw['radius']) : null);
    if (blurRadius != null && blurRadius > 0.1) {
      final sigma = blurRadius.clamp(0.1, 24.0);
      w = ImageFiltered(
        imageFilter: ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
        child: w,
      );
    }

    // 9. scaleEffect, rotationEffect, offset
    final scaleRaw = props['scaleEffect'];
    if (scaleRaw is num && scaleRaw != 1) {
      w = Transform.scale(scale: scaleRaw.toDouble(), child: w);
    } else if (scaleRaw is Map) {
      w = Transform.scale(
        scaleX: _asDouble(scaleRaw['x']) ?? 1.0,
        scaleY: _asDouble(scaleRaw['y']) ?? 1.0,
        child: w,
      );
    }

    final rotRaw = props['rotationEffect'];
    if (rotRaw is num && rotRaw != 0) {
      w = Transform.rotate(angle: rotRaw.toDouble() * math.pi / 180.0, child: w);
    } else if (rotRaw is Map) {
      final rad = _asDouble(rotRaw['radians']) ??
          ((_asDouble(rotRaw['degrees']) ?? 0.0) * math.pi / 180.0);
      if (rad != 0) w = Transform.rotate(angle: rad, child: w);
    }

    final offsetRaw = props['offset'];
    if (offsetRaw is Map) {
      final ox = _asDouble(offsetRaw['x']) ?? 0.0;
      final oy = _asDouble(offsetRaw['y']) ?? 0.0;
      if (ox != 0 || oy != 0) {
        w = Transform.translate(offset: Offset(ox, oy), child: w);
      }
    }

    // 10. opacity
    final opacity = _asDouble(props['opacity']);
    if (opacity != null && opacity < 1.0) {
      w = Opacity(opacity: opacity.clamp(0.0, 1.0), child: w);
    }

    // 10.5. Unified `style={{ ... }}` safe override pipeline
    if (props['style'] is Map) {
      w = ScriptingStyleModifier.apply(
        context,
        child: w,
        rawStyle: props['style'],
        tier: tier,
      );
    }

    // 11. disabled
    if (_asBool(props['disabled'])) {
      w = IgnorePointer(child: Opacity(opacity: 0.48, child: w));
    }

    // 12. onTapGesture, onLongPressGesture & contextMenu (authentic iOS 26 floating Liquid Glass menu!)
    final tapCb = _callbackProp(['onTapGesture']);
    final longPressCb = _callbackProp(['onLongPressGesture']);
    final contextMenuRaw = props['contextMenu'];
    final menuItems = _extractActionItems(contextMenuRaw);
    if (tapCb != null || longPressCb != null || menuItems.isNotEmpty) {
      final wrappedInner = w;
      w = Builder(
        builder: (menuTriggerCtx) {
          void openContextMenu([Offset? globalPos]) {
            if (menuItems.isEmpty) return;
            HapticFeedback.mediumImpact();
            final ro = menuTriggerCtx.findRenderObject();
            final Rect? targetRect =
                (ro is RenderBox && ro.hasSize && ro.attached) ? (ro.localToGlobal(Offset.zero) & ro.size) : null;
            final headerTitle = contextMenuRaw is Map ? contextMenuRaw['title']?.toString() : null;
            unawaited(
              showGrassBagGlassContextMenu(
                menuTriggerCtx,
                tier: tier,
                targetRect: targetRect,
                globalAnchor: globalPos ?? targetRect?.center,
                headerTitle: (headerTitle != null && headerTitle.trim().isNotEmpty) ? headerTitle.trim() : null,
                items: [
                  for (final item in menuItems)
                    GrassBagContextMenuItem(
                      label: item.title,
                      icon: item.icon != null
                          ? GrassBagUiAdapter.resolveIcon(item.icon)
                          : (item.destructive ? CupertinoIcons.trash : CupertinoIcons.sparkles),
                      destructive: item.destructive,
                      onTap: () => _fire(item.callback),
                    ),
                ],
              ),
            );
          }

          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: tapCb != null ? () => _fire(tapCb) : null,
            onLongPressStart: menuItems.isNotEmpty
                ? (d) => openContextMenu(d.globalPosition)
                : (longPressCb != null ? (_) => _fire(longPressCb) : null),
            onSecondaryTapDown: menuItems.isNotEmpty
                ? (d) => openContextMenu(d.globalPosition)
                : null,
            child: wrappedInner,
          );
        },
      );
    }

    // 13. swipeActions modifier (interactive horizontal slide-to-reveal action buttons)
    final swipeRaw = props['swipeActions'];
    final swipeItems = _extractActionItems(swipeRaw);
    if (swipeItems.isNotEmpty) {
      final leadingEdge = swipeRaw is Map &&
          (swipeRaw['edge']?.toString().toLowerCase() == 'leading');
      w = _ScSwipeActionRow(
        leadingEdge: leadingEdge,
        actions: [
          for (final item in swipeItems)
            _ScSwipeAction(
              title: item.title,
              icon: item.icon != null ? GrassBagUiAdapter.resolveIcon(item.icon) : null,
              color: item.destructive
                  ? t.err
                  : (GrassBagUiAdapter.resolveColor(item.tint, t) ?? t.primary),
              onTap: () => _fire(item.callback),
            ),
        ],
        child: w,
      );
    }

    // 14. alert (authentic iOS UIAlertControllerStyle.alert) & confirmationDialog (iOS ActionSheet)
    // Presented via OverlayPortal at Overlay/Navigator level so unbounded parents never
    // fall back to a vertical Column and ancestor ClipRRects never clip the modal.
    final isActionSheet = props['confirmationDialog'] is Map &&
        _unwrapBoolProp((props['confirmationDialog'] as Map)['isPresented']);
    final alertCfg = isActionSheet ? props['confirmationDialog'] : props['alert'];
    if (alertCfg is Map && _unwrapBoolProp(alertCfg['isPresented'])) {
      final alertItems = _extractActionItems(alertCfg['actions']);
      final onDismiss = alertCfg['onDismiss'] ?? alertCfg['onChanged'];
      final aTitle = alertCfg['title']?.toString() ?? '提示';
      final aMessage = (alertCfg['message'] ?? '').toString();
      final baseW = w;
      w = _ScriptingOverlayPresenter(
        key: ValueKey('scripting-overlay-${isActionSheet ? 'action-sheet' : 'alert'}-$aTitle'),
        isPresented: true,
        overlayBuilder: (overlayCtx) {
          final overlayTokens = GrassBagTokens.of(overlayCtx);
          final modalCard = isActionSheet
              ? _buildIosActionSheetModal(
                  overlayCtx,
                  overlayTokens,
                  title: aTitle,
                  message: aMessage,
                  items: alertItems,
                  onDismiss: () => _dismissPresentedFlag(alertCfg['isPresented'], onDismiss),
                )
              : _buildIosAlertDialogModal(
                  overlayCtx,
                  overlayTokens,
                  title: aTitle,
                  message: aMessage,
                  items: alertItems,
                  onDismiss: () => _dismissPresentedFlag(alertCfg['isPresented'], onDismiss),
                );
          return SizedBox.expand(
            child: GestureDetector(
              key: ValueKey(
                isActionSheet
                    ? 'scripting-overlay-confirmation-dialog-backdrop'
                    : 'scripting-overlay-alert-backdrop',
              ),
              behavior: HitTestBehavior.opaque,
              onTap: () => _dismissPresentedFlag(alertCfg['isPresented'], onDismiss),
              child: Container(
                color: Colors.black.withValues(alpha: overlayTokens.isDark ? 0.52 : 0.34),
                padding: EdgeInsets.fromLTRB(
                  16,
                  MediaQuery.paddingOf(overlayCtx).top + 16,
                  16,
                  math.max(16.0, MediaQuery.paddingOf(overlayCtx).bottom + 12.0),
                ),
                alignment: isActionSheet ? Alignment.bottomCenter : Alignment.center,
                child: GestureDetector(
                  onTap: () {}, // Prevent backdrop dismiss when tapping modal content
                  child: modalCard,
                ),
              ),
            ),
          );
        },
        child: baseW,
      );
    }

    // 15. Declarative `sheet` & `fullScreenCover` presentation overlays (multi-detent Liquid Glass sheet)
    // Presented via OverlayPortal at Overlay/Navigator level so sheets always receive
    // full bounded viewport height and are never clipped by ancestor containers.
    final isFullCover = props['fullScreenCover'] is Map &&
        _unwrapBoolProp((props['fullScreenCover'] as Map)['isPresented']);
    final sheetCfg = isFullCover ? props['fullScreenCover'] : props['sheet'];
    if (sheetCfg is Map && _unwrapBoolProp(sheetCfg['isPresented']) && sheetCfg['content'] is ScriptingVNode) {
      final onDismiss = sheetCfg['onDismiss'] ?? sheetCfg['onChanged'];
      final sheetNode = sheetCfg['content'] as ScriptingVNode;
      final sheetTitle = sheetCfg['title']?.toString() ?? '';
      final detentsRaw = sheetCfg['detents'] ??
          sheetCfg['presentationDetents'] ??
          sheetNode.props['presentationDetents'] ??
          sheetNode.props['detents'];
      final detents = ScriptingSheetDetent.parseList(detentsRaw);
      final baseW = w;
      w = _ScriptingOverlayPresenter(
        key: ValueKey('scripting-overlay-${isFullCover ? 'fullscreen' : 'sheet'}-$sheetTitle'),
        isPresented: true,
        overlayBuilder: (_) => SizedBox.expand(
          child: ScriptingInteractiveSheet(
            backgroundChild: const SizedBox.shrink(),
            sheetChild: _renderChild(sheetNode),
            isPresented: true,
            title: sheetTitle,
            detents: detents,
            fullScreenCover: isFullCover,
            onDismiss: () => _dismissPresentedFlag(sheetCfg['isPresented'], onDismiss),
            tier: tier,
            bounded: true,
            overlayMode: true,
          ),
        ),
        child: baseW,
      );
    }

    // 16. Official Scripting `toast` modifier (boolean or Observable<boolean>)
    final toastCfg = props['toast'];
    if (toastCfg is Map && _unwrapBoolProp(toastCfg['isPresented'])) {
      final shellTheme = resolveMiniAppShellTheme(context, tier: tier);
      final pos = (toastCfg['position']?.toString() ?? 'bottom').toLowerCase();
      final bgCol = GrassBagUiAdapter.resolveColor(toastCfg['backgroundColor'], t) ??
          (shellTheme.isDark
              ? shellTheme.colors.surfaceSolid.withValues(alpha: 0.94)
              : shellTheme.colors.text.withValues(alpha: 0.90));
      final txtCol = GrassBagUiAdapter.resolveColor(toastCfg['textColor'], t) ??
          MiniAppThemeColorUtils.accessibleOnColor(bgCol);
      final rad = _asDouble(toastCfg['cornerRadius']) ?? 14.0;
      final toastContent = toastCfg['content'] is ScriptingVNode
          ? _renderChild(toastCfg['content'], fg: txtCol)
          : Text(
              (toastCfg['message'] ?? '').toString(),
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: txtCol),
            );
      final toastPill = GestureDetector(
        onTap: () => _dismissPresentedFlag(toastCfg['isPresented'], toastCfg['onChanged']),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: BoxDecoration(
            color: bgCol,
            borderRadius: BorderRadius.circular(rad),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.22),
                blurRadius: 16,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: toastContent,
        ),
      );
      w = Stack(
        fit: StackFit.passthrough,
        children: [
          w,
          Positioned(
            left: 16,
            right: 16,
            top: pos == 'top' ? (MediaQuery.paddingOf(context).top + 12) : null,
            bottom: pos != 'top' ? (MediaQuery.paddingOf(context).bottom + 20) : null,
            child: Center(child: toastPill),
          ),
        ],
      );
    }

    // 17. Official Scripting chainable `modifiers={modifiers().padding().background(...)}`
    final modChain = props['modifiers'];
    if (modChain is Map && modChain['__gb_modifiers_ops__'] is List) {
      w = _applyOrderedModifierOps(
        context,
        t,
        w,
        (modChain['__gb_modifiers_ops__'] as List).whereType<Map<String, Object?>>().toList(),
      );
    }

    return w;
  }

  bool _unwrapBoolProp(Object? raw) {
    if (raw is Map && raw['__gb_observable__'] is ScriptingObservable) {
      return _asBool((raw['__gb_observable__'] as ScriptingObservable).value);
    }
    return _asBool(raw);
  }

  void _dismissPresentedFlag(Object? flagProp, Object? callback) {
    if (flagProp is Map && flagProp['__gb_observable__'] is ScriptingObservable) {
      (flagProp['__gb_observable__'] as ScriptingObservable).setValue(false);
    }
    if (callback is ScriptingCallable) {
      _fire(callback, [false]);
    }
  }

  /// Authentic Apple iOS 27 Liquid Glass centered alert dialog (`286pt` width,
  /// `24pt` continuous superellipse, real `BackdropFilter`, restrained capsule
  /// action buttons with spring feedback).
  Widget _buildIosAlertDialogModal(
    BuildContext context,
    GrassBagTokens t, {
    required String title,
    required String message,
    required List<({String title, String? icon, String? tint, bool destructive, Object? callback})> items,
    required VoidCallback onDismiss,
  }) {
    final shellTheme = resolveMiniAppShellTheme(context, tier: tier);

    Widget buildCapsuleActionBtn(
      String label, {
      required bool destructive,
      required bool prominent,
      required VoidCallback onTap,
    }) {
      final Color btnBg;
      final Color btnFg;
      if (destructive) {
        btnBg = shellTheme.colors.errorSoft;
        btnFg = shellTheme.isDark
            ? Color.lerp(shellTheme.colors.error, Colors.white, 0.14)!
            : shellTheme.colors.error;
      } else if (prominent) {
        btnBg = shellTheme.colors.primary;
        btnFg = shellTheme.colors.onPrimary;
      } else {
        btnBg = shellTheme.isDark
            ? Colors.white.withValues(alpha: 0.11)
            : Colors.black.withValues(alpha: 0.06);
        btnFg = shellTheme.colors.text;
      }

      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GrassBagSpringTap(
          haptic: true,
          pressedScale: 0.96,
          onTap: onTap,
          child: Container(
            height: 40,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: ShapeDecoration(
              color: btnBg,
              shape: StadiumBorder(
                side: prominent
                    ? BorderSide.none
                    : BorderSide(
                        color: destructive
                            ? shellTheme.colors.error.withValues(alpha: 0.24)
                            : shellTheme.colors.border,
                        width: shellTheme.surface.borderWidth,
                      ),
              ),
            ),
            alignment: Alignment.center,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 15.0,
                fontWeight: prominent || destructive ? FontWeight.w600 : FontWeight.w500,
                letterSpacing: -0.2,
                color: btnFg,
              ),
            ),
          ),
        ),
      );
    }

    final useHorizontalTwo = items.length == 2;
    return ScriptingIos27GlassSurface(
      key: const ValueKey('scripting-ios27-alert-dialog'),
      theme: shellTheme,
      tier: tier,
      width: 288,
      borderRadius: BorderRadius.circular(24),
      clearGlass: false,
      isDialog: true,
      padding: const EdgeInsets.fromLTRB(18, 20, 18, 16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.25,
              color: shellTheme.colors.text,
            ),
          ),
          if (message.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              message.trim(),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13.5,
                height: 1.40,
                color: shellTheme.colors.textSecondary,
              ),
            ),
          ],
          const SizedBox(height: 18),
          if (items.isEmpty)
            buildCapsuleActionBtn('好', destructive: false, prominent: true, onTap: onDismiss)
          else if (useHorizontalTwo)
            Row(
              children: [
                Expanded(
                  child: buildCapsuleActionBtn(
                    items[0].title,
                    destructive: items[0].destructive,
                    prominent: false,
                    onTap: () {
                      _fire(items[0].callback);
                      onDismiss();
                    },
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: buildCapsuleActionBtn(
                    items[1].title,
                    destructive: items[1].destructive,
                    prominent: !items[1].destructive,
                    onTap: () {
                      _fire(items[1].callback);
                      onDismiss();
                    },
                  ),
                ),
              ],
            )
          else
            Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < items.length; i++) ...[
                  if (i > 0) const SizedBox(height: 8),
                  buildCapsuleActionBtn(
                    items[i].title,
                    destructive: items[i].destructive,
                    prominent: i == items.length - 1 && !items[i].destructive,
                    onTap: () {
                      _fire(items[i].callback);
                      onDismiss();
                    },
                  ),
                ],
              ],
            ),
        ],
      ),
    );
  }

  /// Authentic Apple iOS 27 `confirmationDialog` bottom optical Liquid Glass
  /// action sheet + detached floating capsule Cancel button.
  Widget _buildIosActionSheetModal(
    BuildContext context,
    GrassBagTokens t, {
    required String title,
    required String message,
    required List<({String title, String? icon, String? tint, bool destructive, Object? callback})> items,
    required VoidCallback onDismiss,
  }) {
    final shellTheme = resolveMiniAppShellTheme(context, tier: tier);
    final divColor = shellTheme.highContrast
        ? shellTheme.colors.borderStrong
        : shellTheme.colors.border;

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ScriptingIos27GlassSurface(
            theme: shellTheme,
            tier: tier,
            borderRadius: BorderRadius.circular(22),
            clearGlass: false,
            isDialog: true,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (title.trim().isNotEmpty || message.trim().isNotEmpty) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 14, 18, 12),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (title.trim().isNotEmpty)
                          Text(
                            title.trim(),
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: shellTheme.colors.textSecondary,
                            ),
                          ),
                        if (message.trim().isNotEmpty) ...[
                          const SizedBox(height: 3),
                          Text(
                            message.trim(),
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: 12.5, color: shellTheme.colors.textMuted),
                          ),
                        ],
                      ],
                    ),
                  ),
                  Divider(height: 0.5, thickness: 0.5, color: divColor),
                ],
                for (var i = 0; i < items.length; i++) ...[
                  if (i > 0) Divider(height: 0.5, thickness: 0.5, color: divColor),
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GrassBagSpringTap(
                      haptic: true,
                      pressedScale: 0.98,
                      onTap: () {
                        _fire(items[i].callback);
                        onDismiss();
                      },
                      child: SizedBox(
                        height: 52,
                        child: Center(
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (items[i].icon != null) ...[
                                Icon(
                                  GrassBagUiAdapter.resolveIcon(items[i].icon),
                                  size: 18,
                                  color: items[i].destructive
                                      ? shellTheme.colors.error
                                      : shellTheme.colors.primary,
                                ),
                                const SizedBox(width: 8),
                              ],
                              Text(
                                items[i].title,
                                style: TextStyle(
                                  fontSize: 16.5,
                                  fontWeight: FontWeight.w500,
                                  letterSpacing: -0.2,
                                  color: items[i].destructive
                                      ? shellTheme.colors.error
                                      : shellTheme.colors.primary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 10),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GrassBagSpringTap(
              haptic: true,
              pressedScale: 0.97,
              onTap: onDismiss,
              child: ScriptingIos27GlassSurface(
                theme: shellTheme,
                tier: tier,
                isPill: true,
                height: 50,
                clearGlass: false,
                isDialog: true,
                alignment: Alignment.center,
                child: Text(
                  '取消',
                  style: TextStyle(
                    fontSize: 16.5,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.2,
                    color: shellTheme.colors.primary,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _applyOrderedModifierOps(
    BuildContext context,
    GrassBagTokens t,
    Widget child,
    List<Map<String, Object?>> ops,
  ) {
    var w = child;
    for (final op in ops) {
      final name = op['name']?.toString() ?? '';
      final val = op['value'];
      switch (name) {
        case 'padding':
          final pad = _parseEdgeInsets(val == true ? 12.0 : val) ?? const EdgeInsets.all(12);
          w = Padding(padding: pad, child: w);
        case 'background':
          final bgCol = GrassBagUiAdapter.resolveColor(val, t);
          if (bgCol != null) {
            w = ColoredBox(color: bgCol, child: w);
          } else if (val is ScriptingVNode) {
            w = Stack(alignment: Alignment.center, children: [Positioned.fill(child: _renderChild(val)), w]);
          }
        case 'cornerRadius':
          final r = _asDouble(val) ?? 12.0;
          w = ClipRRect(borderRadius: BorderRadius.circular(r), child: w);
        case 'clipShape':
          if (val?.toString().toLowerCase() == 'circle') {
            w = ClipOval(child: w);
          } else if (val?.toString().toLowerCase() == 'capsule') {
            w = ClipRRect(borderRadius: BorderRadius.circular(999), child: w);
          } else {
            w = ClipRRect(borderRadius: BorderRadius.circular(14), child: w);
          }
        case 'opacity':
          final o = (_asDouble(val) ?? 1.0).clamp(0.0, 1.0);
          w = Opacity(opacity: o, child: w);
        case 'frame':
          if (val is Map) {
            final fw = _asDouble(val['width']);
            final fh = _asDouble(val['height']);
            if (fw != null || fh != null) {
              w = SizedBox(width: fw, height: fh, child: w);
            }
          }
        case 'shadow':
          final r = val is Map ? (_asDouble(val['radius']) ?? 10.0) : (_asDouble(val) ?? 8.0);
          w = DecoratedBox(
            decoration: BoxDecoration(
              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.16), blurRadius: r, offset: const Offset(0, 4))],
            ),
            child: w,
          );
        case 'border':
          final col = val is Map
              ? (GrassBagUiAdapter.resolveColor(val['color'] ?? val['style'], t) ?? t.sep)
              : (GrassBagUiAdapter.resolveColor(val, t) ?? t.sep);
          final bw = val is Map ? (_asDouble(val['width']) ?? 1.0) : 1.0;
          w = DecoratedBox(decoration: BoxDecoration(border: Border.all(color: col, width: bw)), child: w);
        case 'scaleEffect':
          final s = _asDouble(val) ?? 1.0;
          w = Transform.scale(scale: s, child: w);
        case 'rotationEffect':
          final deg = val is Map ? (_asDouble(val['degrees']) ?? 0.0) : (_asDouble(val) ?? 0.0);
          w = Transform.rotate(angle: deg * math.pi / 180.0, child: w);
        case 'offset':
          if (val is Map) {
            w = Transform.translate(offset: Offset(_asDouble(val['x']) ?? 0, _asDouble(val['y']) ?? 0), child: w);
          }
        case 'glassEffect':
          w = GrassBagFresnelGlassSurface(borderRadius: 16, child: w);
        case 'onTapGesture':
          if (val is ScriptingCallable) {
            w = GestureDetector(onTap: () => _fire(val), child: w);
          }
        case 'hidden':
          if (_asBool(val, fallback: true)) w = const SizedBox.shrink();
        case 'disabled':
          if (_asBool(val, fallback: true)) w = IgnorePointer(child: Opacity(opacity: 0.45, child: w));
      }
    }
    return w;
  }

  // ---------------------------------------------------------------------------
  // Official scriptingapp.github.io/zh/ Additional View Builders
  // ---------------------------------------------------------------------------

  Widget _buildNavigationSplitView(BuildContext context, GrassBagTokens t, Color? fg) {
    final kids = node.children.where((c) => c != null && c is! bool).toList();
    if (kids.length < 2) {
      return _buildVStack(context, t, spacing: 10, fg: fg);
    }
    return LayoutBuilder(
      builder: (ctx, box) {
        if (box.maxWidth >= 680) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(width: 240, child: _renderChild(kids.first, fg: fg)),
              const SizedBox(width: 14),
              Expanded(child: _renderChild(kids[1], fg: fg)),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            _renderChild(kids.first, fg: fg),
            const SizedBox(height: 12),
            _renderChild(kids[1], fg: fg),
          ],
        );
      },
    );
  }

  Widget _buildControlGroup(BuildContext context, GrassBagTokens t, Color? fg) {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: t.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: t.sep),
      ),
      child: _buildHStack(context, t, fg: fg),
    );
  }

  Widget _buildForEach(BuildContext context, GrassBagTokens t, Color? fg) {
    final spacing = _asDouble(props['spacing']) ?? 8.0;
    final built = <Widget>[];
    final dataProp = props['data'];
    final builder = props['builder'] ?? props['itemBuilder'] ??
        (node.children.length == 1 && node.children.first is ScriptingCallable ? node.children.first : null);
    if (dataProp != null && builder is ScriptingCallable) {
      Object? rawList = dataProp;
      if (rawList is Map && rawList['__gb_observable__'] is ScriptingObservable) {
        rawList = (rawList['__gb_observable__'] as ScriptingObservable).value;
      }
      if (rawList is List) {
        for (var i = 0; i < rawList.length; i++) {
          final res = builder.callSync([rawList[i], i]);
          if (res != null && res is! bool) {
            built.add(_renderChild(res, fg: fg));
          }
        }
      }
    } else if (props['count'] is num && builder is ScriptingCallable) {
      final count = (props['count'] as num).toInt().clamp(0, 500);
      for (var i = 0; i < count; i++) {
        final res = builder.callSync([i]);
        if (res != null && res is! bool) {
          built.add(_renderChild(res, fg: fg));
        }
      }
    } else {
      return _buildVStack(context, t, spacing: spacing, fg: fg);
    }
    if (built.isEmpty) return const SizedBox.shrink();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < built.length; i++) ...[
          if (i > 0 && spacing > 0) SizedBox(height: spacing),
          built[i],
        ],
      ],
    );
  }

  Widget _buildScrollViewReader(BuildContext context, GrassBagTokens t, Color? fg) {
    final proxy = <String, Object?>{
      'scrollTo': ScriptingHostFunction.sync((_) => null),
    };
    final fn = props['builder'] ?? (node.children.length == 1 ? node.children.first : null);
    if (fn is ScriptingCallable) {
      final res = fn.callSync([proxy]);
      return _renderChild(res, fg: fg);
    }
    return _buildVStack(context, t, fg: fg);
  }

  Widget _buildEnvironmentValuesReader(BuildContext context, GrassBagTokens t, Color? fg) {
    final mq = MediaQuery.maybeOf(context);
    final envValues = <String, Object?>{
      'colorScheme': t.isDark ? 'dark' : 'light',
      'colorSchemeContrast': 'standard',
      'displayScale': mq?.devicePixelRatio ?? 2.0,
      'dynamicTypeSize': 'large',
      'horizontalSizeClass': (mq?.size.width ?? 400) >= 700 ? 'regular' : 'compact',
      'verticalSizeClass': 'regular',
      'layoutDirection': 'leftToRight',
      'widgetRenderingMode': 'fullColor',
      'showsWidgetContainerBackground': true,
      'isSearching': false,
      'isPresented': engine.hasPresentedModal,
      'editMode': 'inactive',
      'activityFamily': 'medium',
      'dismiss': ScriptingHostFunction.sync((a) {
        engine.dismissPresented(a.isNotEmpty ? a.first : null);
        return null;
      }),
      'dismissSearch': ScriptingHostFunction.sync((_) => null),
    };
    final fn = props['builder'] ?? (node.children.length == 1 ? node.children.first : null);
    if (fn is ScriptingCallable) {
      final res = fn.callSync([envValues]);
      return _renderChild(res, fg: fg);
    }
    return _buildVStack(context, t, fg: fg);
  }

  Widget _buildNamespaceReader(BuildContext context, GrassBagTokens t, Color? fg) {
    final ns = 'gb-ns-${node.hashCode}';
    final fn = props['builder'] ?? (node.children.length == 1 ? node.children.first : null);
    if (fn is ScriptingCallable) {
      final res = fn.callSync([ns]);
      return _renderChild(res, fg: fg);
    }
    return _buildVStack(context, t, fg: fg);
  }

  Widget _buildTimeBasedLabel(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend, Color? fg) {
    if (node.tag == 'TimerText') {
      return _buildTimerText(context, t, backend, fg);
    }
    DateTime parseDt(Object? raw, DateTime fallback) {
      if (raw is Map && raw['__gb_date__'] is DateTime) return raw['__gb_date__'] as DateTime;
      if (raw is num) return DateTime.fromMillisecondsSinceEpoch(raw.toInt());
      if (raw is String) return DateTime.tryParse(raw) ?? fallback;
      return fallback;
    }

    String fmtDate(DateTime d, String style) {
      final y = d.year.toString().padLeft(4, '0');
      final mo = d.month.toString().padLeft(2, '0');
      final da = d.day.toString().padLeft(2, '0');
      final hh = d.hour.toString().padLeft(2, '0');
      final mm = d.minute.toString().padLeft(2, '0');
      final ss = d.second.toString().padLeft(2, '0');
      return switch (style.toLowerCase()) {
        'time' => '$hh:$mm',
        'timer' => '$hh:$mm:$ss',
        'relative' || 'offset' => _relativeFormat(d),
        _ => '$y-$mo-$da',
      };
    }

    final now = DateTime.now();
    if (node.tag == 'DateLabel') {
      final dt = parseDt(props['date'] ?? props['value'], now);
      final style = (props['style'] ?? 'date').toString();
      return Text(
        fmtDate(dt, style),
        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: fg ?? t.text, fontFeatures: const [FontFeature.tabularFigures()]),
      );
    }
    if (node.tag == 'DateRangeLabel' || node.tag == 'DateIntervalLabel') {
      final from = parseDt(props['from'] ?? props['start'], now);
      final to = parseDt(props['to'] ?? props['end'], now.add(const Duration(hours: 1)));
      return Text(
        '${fmtDate(from, 'time')} – ${fmtDate(to, 'time')}',
        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: fg ?? t.text, fontFeatures: const [FontFeature.tabularFigures()]),
      );
    }
    // TimerIntervalLabel (live countdown / countup)
    final fromMs = parseDt(props['from'], now).millisecondsSinceEpoch;
    final toMs = parseDt(props['to'], now.add(const Duration(minutes: 5))).millisecondsSinceEpoch;
    final countsDown = _asBool(props['countsDown'], fallback: true);
    final showsHours = _asBool(props['showsHours'], fallback: true);
    return _ScLiveTimerInterval(
      fromMs: fromMs,
      toMs: toMs,
      countsDown: countsDown,
      showsHours: showsHours,
      color: fg ?? t.text,
    );
  }

  String _relativeFormat(DateTime dt) {
    final diff = dt.difference(DateTime.now());
    final abs = diff.abs();
    if (abs.inSeconds < 60) return '${abs.inSeconds}秒${diff.isNegative ? '前' : '后'}';
    if (abs.inMinutes < 60) return '${abs.inMinutes}分钟${diff.isNegative ? '前' : '后'}';
    if (abs.inHours < 24) return '${abs.inHours}小时${diff.isNegative ? '前' : '后'}';
    return '${abs.inDays}天${diff.isNegative ? '前' : '后'}';
  }

  Widget _buildOfficialEditorView(BuildContext context, GrassBagTokens t) {
    final ctrl = props['controller'] is Map ? props['controller'] as Map<String, Object?> : null;
    final initial = ctrl?['content']?.toString() ?? props['value']?.toString() ?? _collectText(node.children);
    final readOnly = ctrl?['readOnly'] == true || _asBool(props['readOnly']);
    return _ScInlineCodeEditor(
      initialText: initial,
      readOnly: readOnly,
      onChanged: (next) {
        if (ctrl != null) {
          ctrl['content'] = next;
          if (ctrl['onContentChanged'] is ScriptingCallable) {
            _fire(ctrl['onContentChanged'], [next]);
          }
        }
        final cb = _callbackProp(['onChanged', 'onChange']);
        if (cb != null) _fire(cb, [next]);
      },
    );
  }

  Widget _buildDirectoryBrowserView(BuildContext context, GrassBagTokens t) {
    final iosStyle = GrassBagIos27Style.of(context);
    final dirPath = props['path']?.toString() ?? props['directory']?.toString() ?? '/';
    return GrassBagNeutralGlassCard(
      borderRadius: iosStyle.scaleRadius(18.0),
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          GrassBagFrostedIconBadge(
            icon: CupertinoIcons.folder_fill,
            accent: iosStyle.primary,
            size: 38,
            iconSize: 18,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '目录浏览器',
                  style: iosStyle.textStyle(
                    fontSize: 14.0,
                    fontWeight: FontWeight.w600,
                    color: iosStyle.text,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  dirPath,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: iosStyle.textStyle(
                    fontSize: 12.0,
                    color: iosStyle.textMuted,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMapView(BuildContext context, GrassBagTokens t, Color? fg) {
    final explicitH = _asDouble(props['height']);
    final overlays = node.children.whereType<ScriptingVNode>().toList();
    return LayoutBuilder(
      builder: (ctx, box) {
        final fullBleed = explicitH == null && box.hasBoundedHeight && box.maxHeight > 260;
        final topSafe = fullBleed ? MediaQuery.paddingOf(ctx).top : 0.0;
        return Container(
          height: fullBleed ? box.maxHeight : (explicitH ?? 200.0),
          decoration: BoxDecoration(
            borderRadius: fullBleed ? BorderRadius.zero : BorderRadius.circular(18),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Color.lerp(t.bgTop, t.primary, t.isDark ? 0.14 : 0.12)!,
                Color.lerp(t.bgBottom, t.primary, t.isDark ? 0.22 : 0.20)!,
              ],
            ),
            border: fullBleed ? null : Border.all(color: t.sep),
          ),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            children: [
              Positioned.fill(
                child: CustomPaint(painter: _ScMapGridPainter(color: t.primary.withValues(alpha: 0.14))),
              ),
              Positioned(
                top: topSafe + 10,
                left: 12,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  decoration: BoxDecoration(
                    color: t.card.withValues(alpha: 0.85),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(CupertinoIcons.map_pin_ellipse, size: 13, color: t.primary),
                      const SizedBox(width: 5),
                      Text('MapKit 视图 (${overlays.length} 标注)', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.text)),
                    ],
                  ),
                ),
              ),
              if (overlays.isNotEmpty)
                Align(
                  alignment: Alignment.bottomLeft,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.all(10),
                    child: Row(
                      children: [
                        for (final o in overlays) ...[
                          _renderChild(o, fg: fg),
                          const SizedBox(width: 8),
                        ],
                      ],
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildMapOverlayItem(BuildContext context, GrassBagTokens t, Color? fg) {
    final title = (props['title'] ?? props['label'] ?? _collectText(node.children)).toString().trim();
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: t.card.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: t.sep),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            props['systemImage'] != null
                ? GrassBagUiAdapter.resolveIcon(props['systemImage'].toString())
                : CupertinoIcons.location_solid,
            size: 13,
            color: GrassBagUiAdapter.resolveColor(props['tint'], t) ?? t.primary,
          ),
          if (title.isNotEmpty) ...[
            const SizedBox(width: 5),
            Text(title, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: fg ?? t.text)),
          ],
        ],
      ),
    );
  }

  Widget _buildPath2dShape(BuildContext context, GrassBagTokens t, Color? fg) {
    final pathRaw = props['path'];
    final cmds = pathRaw is Map && pathRaw['__gb_path2d__'] is List
        ? (pathRaw['__gb_path2d__'] as List).whereType<Map<String, Object?>>().toList()
        : const <Map<String, Object?>>[];
    final fillCol = GrassBagUiAdapter.resolveColor(props['fill'], t);
    final strokeCol = GrassBagUiAdapter.resolveColor(props['stroke'] ?? props['foregroundStyle'], t) ?? fg ?? t.primary;
    final strokeW = _asDouble(props['lineWidth']) ?? 2.0;
    return SizedBox(
      width: _asDouble(props['width']) ?? 120,
      height: _asDouble(props['height']) ?? 120,
      child: CustomPaint(
        painter: _ScPath2dPainter(commands: cmds, fillColor: fillCol, strokeColor: strokeCol, strokeWidth: strokeW),
      ),
    );
  }

  Widget _buildNativeMediaCapabilityPlaceholder(BuildContext context, GrassBagTokens t, String tag) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: t.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: t.sep),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(CupertinoIcons.sparkles, size: 15, color: t.primary),
          const SizedBox(width: 8),
          Text(tag, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text2)),
        ],
      ),
    );
  }

  List<({String title, String? icon, String? tint, bool destructive, Object? callback})>
      _extractActionItems(Object? raw) {
    final out = <({String title, String? icon, String? tint, bool destructive, Object? callback})>[];
    void addItem(Object? item) {
      if (item is ScriptingVNode) {
        final title = (item.props['title'] ?? item.props['label'] ?? _collectText(item.children))
            .toString()
            .trim();
        out.add((
          title: title.isNotEmpty ? title : '操作',
          icon: (item.props['systemImage'] ?? item.props['icon'])?.toString(),
          tint: (item.props['tint'] ?? item.props['color'])?.toString(),
          destructive: item.props['role']?.toString().toLowerCase() == 'destructive',
          callback: item.props['action'] ?? item.props['onPress'] ?? item.props['onTap'],
        ));
      } else if (item is Map) {
        final title = (item['title'] ?? item['label'] ?? '操作').toString();
        out.add((
          title: title,
          icon: (item['systemImage'] ?? item['icon'])?.toString(),
          tint: (item['tint'] ?? item['color'])?.toString(),
          destructive: item['destructive'] == true ||
              item['role']?.toString().toLowerCase() == 'destructive',
          callback: item['action'] ?? item['onPress'] ?? item['onTap'],
        ));
      }
    }

    if (raw is List) {
      for (final item in raw) {
        addItem(item);
      }
    } else if (raw is ScriptingVNode) {
      if (raw.tag == 'Button') {
        addItem(raw);
      } else {
        for (final c in raw.children) {
          addItem(c);
        }
      }
    } else if (raw is Map) {
      final list = raw['menuItems'] ?? raw['actions'] ?? raw['items'];
      if (list is List) {
        for (final item in list) {
          addItem(item);
        }
      } else if (list is ScriptingVNode) {
        for (final c in list.children) {
          addItem(c);
        }
      }
    }
    return out;
  }

  double? _resolveCornerRadius() {
    final cr = _asDouble(props['cornerRadius']);
    if (cr != null) return cr;
    final clip = props['clipShape'];
    if (clip is String) {
      return switch (clip.toLowerCase()) {
        'capsule' => 999.0,
        'circle' => 999.0,
        'roundedrectangle' || 'rect' => 14.0,
        _ => null,
      };
    }
    if (clip is Map) {
      final type = (clip['type'] ?? '').toString().toLowerCase();
      if (type == 'capsule' || type == 'circle') return 999.0;
      return _asDouble(clip['cornerRadius']) ?? 14.0;
    }
    return null;
  }

  EdgeInsets? _parseEdgeInsets(Object? raw) {
    if (raw == null || raw == false) return null;
    if (raw == true) return const EdgeInsets.all(12);
    if (raw is num) return EdgeInsets.all(raw.toDouble());
    if (raw is Map) {
      final h = _asDouble(raw['horizontal']) ?? 0.0;
      final v = _asDouble(raw['vertical']) ?? 0.0;
      final all = _asDouble(raw['all']);
      if (all != null) return EdgeInsets.all(all);
      return EdgeInsets.fromLTRB(
        _asDouble(raw['leading'] ?? raw['left']) ?? h,
        _asDouble(raw['top']) ?? v,
        _asDouble(raw['trailing'] ?? raw['right']) ?? h,
        _asDouble(raw['bottom']) ?? v,
      );
    }
    return null;
  }

  CrossAxisAlignment _parseCrossAlign(
    Object? raw, {
    CrossAxisAlignment fallback = CrossAxisAlignment.center,
  }) {
    final s = raw?.toString().toLowerCase() ?? '';
    return switch (s) {
      'leading' || 'start' || 'left' => CrossAxisAlignment.start,
      'center' => CrossAxisAlignment.center,
      'trailing' || 'end' || 'right' => CrossAxisAlignment.end,
      'stretch' => CrossAxisAlignment.stretch,
      _ => fallback,
    };
  }

  CrossAxisAlignment _parseRowCrossAlign(Object? raw) {
    final s = raw?.toString().toLowerCase() ?? '';
    return switch (s) {
      'top' => CrossAxisAlignment.start,
      'bottom' => CrossAxisAlignment.end,
      _ => CrossAxisAlignment.center,
    };
  }

  Alignment _parseAlignment(Object? raw) {
    final s = raw?.toString().toLowerCase() ?? '';
    return switch (s) {
      'leading' || 'centerleading' => Alignment.centerLeft,
      'trailing' || 'centertrailing' => Alignment.centerRight,
      'top' => Alignment.topCenter,
      'bottom' => Alignment.bottomCenter,
      'topleading' => Alignment.topLeft,
      'toptrailing' => Alignment.topRight,
      'bottomleading' => Alignment.bottomLeft,
      'bottomtrailing' => Alignment.bottomRight,
      _ => Alignment.center,
    };
  }
}

class _ScriptingTabView extends StatefulWidget {
  const _ScriptingTabView({
    required this.node,
    required this.engine,
    required this.tier,
    required this.onPushRoute,
    this.onCopied,
  });

  final ScriptingVNode node;
  final ScriptingEngine engine;
  final GrassBagGlassTier tier;
  final void Function(String title, ScriptingVNode destination) onPushRoute;
  final ValueChanged<String>? onCopied;

  @override
  State<_ScriptingTabView> createState() => _ScriptingTabViewState();
}

class _ScriptingTabViewState extends State<_ScriptingTabView> {
  int _selectedIdx = 0;

  @override
  Widget build(BuildContext context) {
    final tabs = widget.node.children.whereType<ScriptingVNode>().toList(growable: false);
    if (tabs.isEmpty) return const SizedBox.shrink();

    final rawSel = widget.node.props['selection'] ?? widget.node.props['tabIndex'];
    ScriptingObservable? selObservable;
    Object? resolvedSel = rawSel;
    if (rawSel is Map && rawSel['__gb_observable__'] is ScriptingObservable) {
      selObservable = rawSel['__gb_observable__'] as ScriptingObservable;
      resolvedSel = selObservable.value;
    }

    int activeIdx = _selectedIdx.clamp(0, tabs.length - 1);
    if (resolvedSel is num) {
      final byVal = tabs.indexWhere((tab) => tab.props['value'] == resolvedSel || tab.props['tag'] == resolvedSel);
      activeIdx = (byVal >= 0 ? byVal : resolvedSel.toInt()).clamp(0, tabs.length - 1);
    } else if (resolvedSel is String && resolvedSel.isNotEmpty) {
      final matched = tabs.indexWhere(
        (tab) => (tab.props['value'] ?? tab.props['tag'] ?? tab.props['title']).toString() == resolvedSel,
      );
      if (matched >= 0) activeIdx = matched;
    }

    final labels = [
      for (var i = 0; i < tabs.length; i++)
        (tabs[i].props['title'] ?? tabs[i].props['label'] ?? '标签 ${i + 1}').toString(),
    ];
    final icons = [
      for (var i = 0; i < tabs.length; i++)
        (tabs[i].props['systemImage'] ?? tabs[i].props['icon'])?.toString(),
    ];
    final badges = [
      for (var i = 0; i < tabs.length; i++)
        tabs[i].props['badge']?.toString().trim(),
    ];
    final tabStyle = (widget.node.props['tabViewStyle'] ?? '').toString().trim().toLowerCase();

    final onChange = widget.node.props['onChanged'] ?? widget.node.props['onTabIndexChanged'];
    final backend = GrassBagUiAdapter.of(context);
    final t = GrassBagTokens.of(context);
    final accentTint =
        GrassBagUiAdapter.resolveColor(widget.node.props['tint'] ?? widget.node.props['accentColor'], t) ??
            t.primary;

    void selectTab(int next) {
      HapticFeedback.selectionClick();
      setState(() => _selectedIdx = next);
      final nextVal = tabs[next].props['value'] ?? tabs[next].props['tag'] ?? next;
      if (selObservable != null) {
        selObservable.setValue(nextVal);
      }
      if (onChange is ScriptingCallable) {
        unawaited(widget.engine.invokeCallback(onChange, [nextVal]));
      }
    }

    // Authentic SwiftUI `tabViewStyle="page"` swipeable carousel + iOS UIPageControl dots!
    if (tabStyle == 'page') {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          AnimatedSwitcher(
            duration: const Duration(milliseconds: 220),
            child: KeyedSubtree(
              key: ValueKey('page-tab-$activeIdx'),
              child: _ScNodeWidget(
                node: tabs[activeIdx],
                engine: widget.engine,
                tier: widget.tier,
                onPushRoute: widget.onPushRoute,
                onCopied: widget.onCopied,
              ),
            ),
          ),
          if (tabs.length > 1) ...[
            const SizedBox(height: 10),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                for (var i = 0; i < tabs.length; i++)
                  GestureDetector(
                    onTap: () => selectTab(i),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 180),
                      margin: const EdgeInsets.symmetric(horizontal: 3.5),
                      width: i == activeIdx ? 18 : 7,
                      height: 7,
                      decoration: ShapeDecoration(
                        color: i == activeIdx ? accentTint : t.text3.withValues(alpha: 0.35),
                        shape: const StadiumBorder(),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ],
      );
    }

    final tabBarStyle = ScriptingTabBarStyle.parse(
      widget.node.props['tabBarStyle'] ?? widget.node.props['barStyle'],
    );
    final explicitAccent = GrassBagUiAdapter.resolveColor(
      widget.node.props['tint'] ?? widget.node.props['accentColor'],
      t,
    );
    final tabItems = [
      for (var i = 0; i < tabs.length; i++)
        ScriptingTabBarItem(
          label: labels[i],
          icon: icons[i] != null && icons[i]!.isNotEmpty
              ? GrassBagUiAdapter.resolveIcon(icons[i])
              : CupertinoIcons.circle_grid_3x3_fill,
          badge: badges[i],
        ),
    ];
    final tabChildren = [
      for (var i = 0; i < tabs.length; i++)
        KeyedSubtree(
          key: ValueKey('tab-pane-$i'),
          child: _ScNodeWidget(
            node: tabs[i],
            engine: widget.engine,
            tier: widget.tier,
            onPushRoute: widget.onPushRoute,
            onCopied: widget.onCopied,
          ),
        ),
    ];

    return LayoutBuilder(
      builder: (ctx, box) {
        if (!box.hasBoundedHeight) {
          // Embedded preview / unbounded scroll fallback (preserves tab subtrees via IndexedStack)
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              backend.buildSegmentedControl(
                ctx,
                labels: labels,
                selectedIndex: activeIdx,
                tier: widget.tier,
                onSelected: selectTab,
              ),
              const SizedBox(height: 12),
              IndexedStack(
                index: activeIdx,
                children: tabChildren,
              ),
            ],
          );
        }

        return ScriptingFloatingGlassTabBar(
          items: tabItems,
          selectedIndex: activeIdx,
          onSelected: selectTab,
          style: tabBarStyle,
          accentColor: explicitAccent,
          tier: widget.tier,
          children: tabChildren,
        );
      },
    );
  }
}

class _ScControlledTextField extends StatefulWidget {
  const _ScControlledTextField({
    required this.value,
    required this.placeholder,
    required this.maxLines,
    required this.obscureText,
    required this.backend,
    required this.onChanged,
    this.label,
    this.onSubmitted,
  });

  final String value;
  final String? label;
  final String placeholder;
  final int maxLines;
  final bool obscureText;
  final GbUiRenderBackend backend;
  final ValueChanged<String> onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  State<_ScControlledTextField> createState() => _ScControlledTextFieldState();
}

class _ScControlledTextFieldState extends State<_ScControlledTextField> {
  late final TextEditingController _ctrl;
  late final FocusNode _focusNode;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.value);
    _focusNode = FocusNode()..addListener(_handleFocusChange);
  }

  void _handleFocusChange() {
    if (_focused != _focusNode.hasFocus) {
      setState(() => _focused = _focusNode.hasFocus);
    }
  }

  @override
  void didUpdateWidget(covariant _ScControlledTextField oldWidget) {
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
    _focusNode.removeListener(_handleFocusChange);
    _focusNode.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final isGlass = style.surfaceStyle == MiniAppSurfaceStyle.liquidGlass ||
        style.surfaceStyle == MiniAppSurfaceStyle.frosted;
    final radius = style.scaleRadius(14.0);
    final fill = isGlass
        ? (style.isDark
            ? Colors.white.withValues(alpha: _focused ? 0.11 : 0.075)
            : Colors.white.withValues(alpha: _focused ? 0.88 : 0.72))
        : (style.surfaceStyle == MiniAppSurfaceStyle.outlined
            ? style.surfaceSolid
            : style.surfaceSecondary);
    final borderColor = _focused
        ? style.primary
        : (style.highContrast ? style.borderStrong : style.border);
    final borderWidth = _focused ? 1.25 : style.borderWidth;
    final focusShadow = _focused && !style.highContrast
        ? [
            BoxShadow(
              color: style.primary.withValues(alpha: style.isDark ? 0.24 : 0.16),
              blurRadius: 10,
              spreadRadius: 0.5,
            ),
          ]
        : null;

    final fieldBox = AnimatedContainer(
      key: const ValueKey('scripting-ios27-text-field'),
      duration: style.reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 160),
      curve: Curves.easeOutCubic,
      padding: EdgeInsets.symmetric(
        horizontal: 13,
        vertical: widget.maxLines > 1 ? 10 : 2,
      ),
      decoration: ShapeDecoration(
        color: fill,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(radius),
          side: BorderSide(color: borderColor, width: borderWidth),
        ),
        shadows: focusShadow,
      ),
      child: TextField(
        controller: _ctrl,
        focusNode: _focusNode,
        maxLines: widget.obscureText ? 1 : widget.maxLines,
        obscureText: widget.obscureText,
        onChanged: widget.onChanged,
        onSubmitted: widget.onSubmitted,
        style: style.textStyle(
          fontSize: 14.5,
          height: 1.38,
          color: style.text,
        ),
        cursorColor: style.primary,
        decoration: InputDecoration(
          isDense: true,
          border: InputBorder.none,
          hintText: widget.placeholder,
          hintStyle: style.textStyle(
            fontSize: 14.5,
            color: style.textMuted,
          ),
          contentPadding: EdgeInsets.symmetric(
            vertical: widget.maxLines > 1 ? 2 : 9,
          ),
        ),
      ),
    );

    if (widget.label == null || widget.label!.trim().isEmpty) {
      return fieldBox;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 6),
          child: Text(
            widget.label!.trim(),
            style: style.textStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: style.textSecondary,
            ),
          ),
        ),
        fieldBox,
      ],
    );
  }
}

/// Apple iOS 27 translucent Liquid Glass capsule SearchBar with focus halo and
/// clear button.
class _ScIos27SearchBar extends StatefulWidget {
  const _ScIos27SearchBar({
    required this.value,
    required this.placeholder,
    required this.tier,
    required this.onChanged,
    this.onSubmitted,
  });

  final String value;
  final String placeholder;
  final GrassBagGlassTier tier;
  final ValueChanged<String> onChanged;
  final ValueChanged<String>? onSubmitted;

  @override
  State<_ScIos27SearchBar> createState() => _ScIos27SearchBarState();
}

class _ScIos27SearchBarState extends State<_ScIos27SearchBar> {
  late final TextEditingController _ctrl;
  late final FocusNode _focusNode;
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.value);
    _focusNode = FocusNode()..addListener(_onFocus);
  }

  void _onFocus() {
    if (_focused != _focusNode.hasFocus) {
      setState(() => _focused = _focusNode.hasFocus);
    }
  }

  @override
  void didUpdateWidget(covariant _ScIos27SearchBar oldWidget) {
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
    _focusNode.removeListener(_onFocus);
    _focusNode.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = GrassBagIos27Style.of(context);
    final shellTheme = resolveMiniAppShellTheme(context, tier: widget.tier);
    final floatingTier = resolveMiniAppFloatingGlassTier(
      shellTheme,
      tier: widget.tier,
    );
    final useRealGlass = floatingTier != GrassBagGlassTier.solid &&
        !style.highContrast &&
        !style.reduceTransparency;
    final fill = style.surfaceStyle == MiniAppSurfaceStyle.outlined
        ? style.surfaceSolid
        : style.surfaceSecondary;
    final borderColor = _focused
        ? style.primary
        : (style.highContrast ? style.borderStrong : style.border);

    final row = Row(
      children: [
        Icon(
          CupertinoIcons.search,
          size: 16,
          color: _focused ? style.primary : style.textMuted,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: _ctrl,
            focusNode: _focusNode,
            onChanged: (v) {
              setState(() {});
              widget.onChanged(v);
            },
            onSubmitted: widget.onSubmitted,
            style: style.textStyle(fontSize: 14.0, color: style.text),
            cursorColor: style.primary,
            decoration: InputDecoration(
              isDense: true,
              border: InputBorder.none,
              hintText: widget.placeholder,
              hintStyle: style.textStyle(fontSize: 14.0, color: style.textMuted),
              contentPadding: const EdgeInsets.symmetric(vertical: 8),
            ),
          ),
        ),
        if (_ctrl.text.isNotEmpty)
          GestureDetector(
            onTap: () {
              _ctrl.clear();
              setState(() {});
              widget.onChanged('');
            },
            child: Icon(
              CupertinoIcons.clear_circled_solid,
              size: 16,
              color: style.textMuted,
            ),
          ),
      ],
    );

    if (useRealGlass) {
      return GrassBagGlass(
        key: const ValueKey('scripting-ios27-search-bar'),
        tier: floatingTier,
        borderRadius: 999.0,
        height: 40.0,
        clearGlass: true,
        interactiveGlow: true,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        clipBehavior: Clip.antiAlias,
        child: row,
      );
    }

    return AnimatedContainer(
      key: const ValueKey('scripting-ios27-search-bar'),
      duration: style.reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 160),
      height: 38,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: ShapeDecoration(
        color: fill,
        shape: StadiumBorder(
          side: BorderSide(
            color: borderColor,
            width: _focused ? 1.2 : style.borderWidth,
          ),
        ),
        shadows: _focused && !style.highContrast
            ? [
                BoxShadow(
                  color: style.primary.withValues(alpha: style.isDark ? 0.22 : 0.14),
                  blurRadius: 10,
                ),
              ]
            : null,
      ),
      child: row,
    );
  }
}

class _ScSwipeAction {
  const _ScSwipeAction({
    required this.title,
    required this.color,
    required this.onTap,
    this.icon,
  });

  final String title;
  final IconData? icon;
  final Color color;
  final VoidCallback onTap;
}

class _ScSwipeActionRow extends StatefulWidget {
  const _ScSwipeActionRow({
    required this.leadingEdge,
    required this.actions,
    required this.child,
  });

  final bool leadingEdge;
  final List<_ScSwipeAction> actions;
  final Widget child;

  @override
  State<_ScSwipeActionRow> createState() => _ScSwipeActionRowState();
}

class _ScSwipeActionRowState extends State<_ScSwipeActionRow> {
  double _revealFraction = 0.0;
  bool _dragging = false;

  double get _maxExtent => (widget.actions.length * 74.0).clamp(74.0, 224.0);

  @override
  Widget build(BuildContext context) {
    final open = _revealFraction > 0.02;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragStart: (_) => setState(() => _dragging = true),
      onHorizontalDragUpdate: (d) {
        final signedDelta = widget.leadingEdge ? d.delta.dx : -d.delta.dx;
        setState(() {
          _revealFraction = (_revealFraction + signedDelta / _maxExtent).clamp(0.0, 1.0);
        });
      },
      onHorizontalDragEnd: (details) {
        final vx = details.primaryVelocity ?? 0;
        final signedV = widget.leadingEdge ? vx : -vx;
        final snapOpen = signedV > 180 || (signedV >= -180 && _revealFraction > 0.42);
        if (snapOpen && _revealFraction < 0.95) {
          HapticFeedback.selectionClick();
        }
        setState(() {
          _dragging = false;
          _revealFraction = snapOpen ? 1.0 : 0.0;
        });
      },
      onHorizontalDragCancel: () => setState(() {
        _dragging = false;
        _revealFraction = _revealFraction > 0.5 ? 1.0 : 0.0;
      }),
      child: Row(
        children: [
          if (widget.leadingEdge)
            AnimatedContainer(
              duration: _dragging ? Duration.zero : const Duration(milliseconds: 210),
              curve: Curves.easeOutCubic,
              width: _maxExtent * _revealFraction,
              clipBehavior: Clip.hardEdge,
              decoration: const BoxDecoration(),
              child: open ? _buildActionPills() : const SizedBox.shrink(),
            ),
          if (widget.leadingEdge && open) const SizedBox(width: 8),
          Expanded(child: widget.child),
          if (!widget.leadingEdge && open) const SizedBox(width: 8),
          if (!widget.leadingEdge)
            AnimatedContainer(
              duration: _dragging ? Duration.zero : const Duration(milliseconds: 210),
              curve: Curves.easeOutCubic,
              width: _maxExtent * _revealFraction,
              clipBehavior: Clip.hardEdge,
              decoration: const BoxDecoration(),
              child: open ? _buildActionPills() : const SizedBox.shrink(),
            ),
        ],
      ),
    );
  }

  Widget _buildActionPills() {
    return GbMiniAppAvoidanceRegion(
      weight: 3.5,
      label: 'swipe_actions',
      child: Row(
        children: [
          for (var i = 0; i < widget.actions.length; i++) ...[
            if (i > 0) const SizedBox(width: 4),
            Expanded(
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setState(() => _revealFraction = 0.0);
                    widget.actions[i].onTap();
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
                    decoration: ShapeDecoration(
                      color: widget.actions[i].color,
                      shape: RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(11)),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        if (widget.actions[i].icon != null) ...[
                          Icon(widget.actions[i].icon, size: 15, color: Colors.white),
                          const SizedBox(height: 2),
                        ],
                        Text(
                          widget.actions[i].title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: Colors.white,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ScCircularProgressPainter extends CustomPainter {
  const _ScCircularProgressPainter({
    required this.ratio,
    required this.color,
    required this.trackColor,
  });

  final double ratio;
  final Color color;
  final Color trackColor;

  @override
  void paint(Canvas canvas, Size size) {
    const strokeW = 3.0;
    final rect = Rect.fromCircle(
      center: Offset(size.width / 2, size.height / 2),
      radius: (math.min(size.width, size.height) - strokeW) / 2,
    );
    canvas.drawArc(
      rect,
      0,
      math.pi * 2,
      false,
      Paint()
        ..color = trackColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeW,
    );
    if (ratio > 0.001) {
      canvas.drawArc(
        rect,
        -math.pi / 2,
        math.pi * 2 * ratio.clamp(0.0, 1.0),
        false,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = strokeW
          ..strokeCap = StrokeCap.round,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _ScCircularProgressPainter old) =>
      old.ratio != ratio || old.color != color || old.trackColor != trackColor;
}

class _ScLiveTimerInterval extends StatefulWidget {
  const _ScLiveTimerInterval({
    required this.fromMs,
    required this.toMs,
    required this.countsDown,
    required this.showsHours,
    required this.color,
  });

  final int fromMs;
  final int toMs;
  final bool countsDown;
  final bool showsHours;
  final Color color;

  @override
  State<_ScLiveTimerInterval> createState() => _ScLiveTimerIntervalState();
}

class _ScLiveTimerIntervalState extends State<_ScLiveTimerInterval> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final remainingMs = widget.countsDown
        ? (widget.toMs - now).clamp(0, widget.toMs - widget.fromMs)
        : (now - widget.fromMs).clamp(0, widget.toMs - widget.fromMs);
    final totalSec = remainingMs ~/ 1000;
    final h = totalSec ~/ 3600;
    final m = (totalSec % 3600) ~/ 60;
    final s = totalSec % 60;
    String p2(int n) => n.toString().padLeft(2, '0');
    final label = (widget.showsHours && h > 0) ? '${p2(h)}:${p2(m)}:${p2(s)}' : '${p2(m)}:${p2(s)}';
    return Text(
      label,
      style: TextStyle(
        fontSize: 15,
        fontWeight: FontWeight.w700,
        color: widget.color,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
  }
}

class _ScInlineCodeEditor extends StatefulWidget {
  const _ScInlineCodeEditor({
    required this.initialText,
    required this.readOnly,
    required this.onChanged,
  });

  final String initialText;
  final bool readOnly;
  final ValueChanged<String> onChanged;

  @override
  State<_ScInlineCodeEditor> createState() => _ScInlineCodeEditorState();
}

class _ScInlineCodeEditorState extends State<_ScInlineCodeEditor> {
  late final TextEditingController _ctrl = TextEditingController(text: widget.initialText);

  @override
  void didUpdateWidget(covariant _ScInlineCodeEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialText != oldWidget.initialText && widget.initialText != _ctrl.text) {
      _ctrl.text = widget.initialText;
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
      constraints: const BoxConstraints(minHeight: 160),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: resolveMiniAppShellTheme(context).colors.backgroundGrouped,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: t.sep),
      ),
      child: TextField(
        controller: _ctrl,
        readOnly: widget.readOnly,
        maxLines: null,
        minLines: 6,
        onChanged: widget.onChanged,
        style: TextStyle(
          fontFamily: 'SF Mono',
          fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
          fontSize: 12.5,
          height: 1.5,
          color: t.text,
        ),
        decoration: const InputDecoration(
          border: InputBorder.none,
          isDense: true,
          contentPadding: EdgeInsets.zero,
        ),
      ),
    );
  }
}

class _ScMapGridPainter extends CustomPainter {
  const _ScMapGridPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.0;
    const step = 28.0;
    for (double x = 0; x < size.width; x += step) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (double y = 0; y < size.height; y += step) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _ScMapGridPainter oldDelegate) => oldDelegate.color != color;
}

class _ScPath2dPainter extends CustomPainter {
  const _ScPath2dPainter({
    required this.commands,
    required this.fillColor,
    required this.strokeColor,
    required this.strokeWidth,
  });

  final List<Map<String, Object?>> commands;
  final Color? fillColor;
  final Color strokeColor;
  final double strokeWidth;

  double _d(Object? v) => v is num ? v.toDouble() : double.tryParse(v?.toString() ?? '') ?? 0.0;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path();
    for (final c in commands) {
      switch (c['op']?.toString()) {
        case 'moveTo':
          path.moveTo(_d(c['x']), _d(c['y']));
        case 'lineTo':
          path.lineTo(_d(c['x']), _d(c['y']));
        case 'rect':
          path.addRect(Rect.fromLTWH(_d(c['x']), _d(c['y']), _d(c['w']), _d(c['h'])));
        case 'rrect':
          final r = _d(c['r']);
          path.addRRect(RRect.fromRectAndRadius(Rect.fromLTWH(_d(c['x']), _d(c['y']), _d(c['w']), _d(c['h'])), Radius.circular(r)));
        case 'oval':
          path.addOval(Rect.fromLTWH(_d(c['x']), _d(c['y']), _d(c['w']), _d(c['h'])));
        case 'quad':
          path.quadraticBezierTo(_d(c['cx']), _d(c['cy']), _d(c['x']), _d(c['y']));
        case 'cubic':
          path.cubicTo(_d(c['c1x']), _d(c['c1y']), _d(c['c2x']), _d(c['c2y']), _d(c['x']), _d(c['y']));
        case 'close':
          path.close();
      }
    }
    if (fillColor != null) {
      canvas.drawPath(path, Paint()..color = fillColor!..style = PaintingStyle.fill);
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = strokeColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(covariant _ScPath2dPainter oldDelegate) =>
      oldDelegate.commands != commands ||
      oldDelegate.fillColor != fillColor ||
      oldDelegate.strokeColor != strokeColor ||
      oldDelegate.strokeWidth != strokeWidth;
}

/// Presents Scripting modal surfaces (`alert`, `confirmationDialog`, `sheet`,
/// `fullScreenCover`) in the nearest ancestor [Overlay] via [OverlayPortal],
/// preventing unbounded-parent `Column` fallback and ancestor `ClipRRect`
/// clipping while preserving full inherited theme/token context.
class _ScriptingOverlayPresenter extends StatefulWidget {
  const _ScriptingOverlayPresenter({
    super.key,
    required this.isPresented,
    required this.overlayBuilder,
    required this.child,
  });

  final bool isPresented;
  final WidgetBuilder overlayBuilder;
  final Widget child;

  @override
  State<_ScriptingOverlayPresenter> createState() => _ScriptingOverlayPresenterState();
}

class _ScriptingOverlayPresenterState extends State<_ScriptingOverlayPresenter> {
  final OverlayPortalController _controller = OverlayPortalController();

  @override
  void initState() {
    super.initState();
    if (widget.isPresented) {
      _controller.show();
    }
  }

  @override
  void didUpdateWidget(covariant _ScriptingOverlayPresenter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isPresented != widget.isPresented) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (widget.isPresented) {
          if (!_controller.isShowing) _controller.show();
        } else {
          if (_controller.isShowing) _controller.hide();
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final hasOverlay = Overlay.maybeOf(context) != null;
    if (!hasOverlay) {
      if (!widget.isPresented) return widget.child;
      return Stack(
        fit: StackFit.passthrough,
        children: [
          widget.child,
          Positioned.fill(child: widget.overlayBuilder(context)),
        ],
      );
    }
    return OverlayPortal(
      controller: _controller,
      overlayChildBuilder: (overlayCtx) => Material(
        type: MaterialType.transparency,
        child: widget.overlayBuilder(overlayCtx),
      ),
      child: widget.child,
    );
  }
}
