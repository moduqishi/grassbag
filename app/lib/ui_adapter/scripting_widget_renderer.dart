import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../services/native_bridge.dart';
import '../theme/grassbag_glass.dart';
import '../theme/grassbag_theme.dart';
import '../ui/common/grassbag_sheets.dart';
import '../ui/sdui/sdui_renderer.dart';
import 'flutter_impeller_backend.dart';
import 'gb_rich_components.dart';
import 'scripting_runtime.dart';
import 'ui_backend.dart';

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

  @override
  State<ScriptingVNodeRenderer> createState() => _ScriptingVNodeRendererState();
}

class _ScriptingVNodeRendererState extends State<ScriptingVNodeRenderer> {
  final List<_NavPushedRoute> _navStack = <_NavPushedRoute>[];

  void _pushDestination(String title, ScriptingVNode dest) {
    setState(() {
      _navStack.add(_NavPushedRoute(title: title, node: dest));
    });
  }

  void _popDestination() {
    if (_navStack.isEmpty) return;
    setState(() => _navStack.removeLast());
  }

  @override
  Widget build(BuildContext context) {
    final activeNode = _navStack.isNotEmpty ? _navStack.last.node : widget.node;
    final t = GrassBagTokens.of(context);
    final inner = _ScNodeWidget(
      node: activeNode,
      engine: widget.engine,
      tier: widget.tier,
      onPushRoute: _pushDestination,
      onCopied: widget.onCopied,
    );

    if (_navStack.isEmpty) return inner;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Row(
            children: [
              GrassBagSecondaryGlassButton(
                label: '返回',
                icon: CupertinoIcons.chevron_back,
                height: 34,
                tier: widget.tier,
                onTap: _popDestination,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  _navStack.last.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: t.text,
                  ),
                ),
              ),
            ],
          ),
        ),
        inner,
      ],
    );
  }
}

class _NavPushedRoute {
  const _NavPushedRoute({required this.title, required this.node});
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
  });

  final ScriptingVNode node;
  final ScriptingEngine engine;
  final GrassBagGlassTier tier;
  final void Function(String title, ScriptingVNode destination) onPushRoute;
  final ValueChanged<String>? onCopied;
  final Color? inheritedForeground;
  final bool insideHorizontal;

  Map<String, Object?> get props => node.props;

  Widget _renderChild(
    Object? raw, {
    Color? fg,
    bool inHorizontal = false,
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
            fontSize: 14,
            height: 1.4,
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

  double? _asDouble(Object? raw) {
    if (raw is num) return raw.toDouble();
    if (raw is String) return double.tryParse(raw.trim());
    return null;
  }

  bool _asBool(Object? raw, {bool fallback = false}) {
    if (raw is bool) return raw;
    if (raw is num) return raw != 0;
    if (raw is String) {
      final l = raw.trim().toLowerCase();
      if (l == 'true' || l == '1') return true;
      if (l == 'false' || l == '0') return false;
    }
    return fallback;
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
    if (_asBool(props['hidden'])) return const SizedBox.shrink();

    final t = GrassBagTokens.of(context);
    final backend = GrassBagUiAdapter.of(context);
    final fgOverride = GrassBagUiAdapter.resolveColor(
      props['foregroundStyle'] ?? props['foregroundColor'] ?? props['color'],
      t,
    );
    final effectiveFg = fgOverride ?? inheritedForeground;

    Widget core;
    if (node.isFragment) {
      core = _buildVStack(context, t, spacing: 8, fg: effectiveFg);
    } else {
      switch (node.tag) {
        case 'NavigationStack' || 'NavigationView':
          core = _buildNavigationStack(context, t, effectiveFg);
        case 'NavigationLink':
          core = _buildNavigationLink(context, t, backend, effectiveFg);
        case 'VStack' || 'LazyVStack' || 'Group':
          core = _buildVStack(context, t, fg: effectiveFg);
        case 'HStack' || 'LazyHStack':
          core = _buildHStack(context, t, fg: effectiveFg);
        case 'ZStack':
          core = _buildZStack(context, t, effectiveFg);
        case 'LazyVGrid' || 'Grid' || 'MetricGrid':
          core = _buildGrid(context, t, effectiveFg);
        case 'GridRow':
          core = _buildHStack(context, t, fg: effectiveFg);
        case 'ScrollView':
          core = _buildScrollView(context, t, effectiveFg);
        case 'List' || 'Form':
          core = _buildListOrForm(context, t, effectiveFg);
        case 'Section' || 'GroupBox' || 'Card':
          core = _buildSectionOrCard(context, t, backend, effectiveFg);
        case 'DisclosureGroup':
          core = _buildDisclosureGroup(context, t, backend, effectiveFg);
        case 'TabView':
          core = _ScriptingTabView(
            node: node,
            engine: engine,
            tier: tier,
            onPushRoute: onPushRoute,
            onCopied: onCopied,
          );
        case 'Tab':
          core = _buildVStack(context, t, spacing: 10, fg: effectiveFg);
        case 'ForEach':
          core = _buildVStack(context, t, spacing: _asDouble(props['spacing']) ?? 8, fg: effectiveFg);
        case 'Text':
          core = _buildText(context, t, effectiveFg);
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
        case 'Image' || 'AsyncImage':
          core = _buildImage(context, t, effectiveFg);
        case 'Button':
          core = _buildButton(context, t, backend, effectiveFg);
        case 'Link':
          core = _buildLink(context, t, backend);
        case 'Toggle':
          core = _buildToggle(context, t, backend);
        case 'TextField' || 'SecureField' || 'TextEditor':
          core = _buildTextField(context, backend);
        case 'SearchBar':
          core = _buildSearchBar(context, backend);
        case 'Slider':
          core = _buildSlider(context, t, backend);
        case 'Stepper':
          core = _buildStepper(context, backend);
        case 'Picker':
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
        case 'Spacer':
          core = _buildSpacer();
        case 'Divider':
          core = Divider(height: 1, thickness: 0.7, color: t.sep);
        case 'Menu':
          core = _buildMenu(context, t, backend);
        case 'ContentUnavailableView':
          core = _buildEmptyView(context, backend);
        case 'WebView':
          core = _buildWebView(context, backend);
        case 'Chart':
          core = _buildChart(context, t, backend);
        case 'Rectangle' || 'RoundedRectangle' || 'Circle' || 'Capsule' || 'Ellipse':
          core = _buildShape(context, t, backend, effectiveFg);
        case 'EmptyView':
          core = const SizedBox.shrink();

        // GrassBag Extended Flagship Components
        case 'HeroCard':
          core = _buildHeroCard(context, t, backend);
        case 'MetricCard':
          core = backend.buildMetric(
            context,
            label: (props['label'] ?? props['title'] ?? '').toString(),
            value: (props['value'] ?? _collectText(node.children)).toString(),
            delta: props['delta']?.toString() ?? props['hint']?.toString(),
            tone: _asTone(props['tone'], fallback: GbSemanticTone.accent),
          );
        case 'Badge':
          core = backend.buildBadge(
            context,
            label: (props['label'] ?? props['title'] ?? _collectText(node.children)).toString(),
            tone: _asTone(props['tone'], fallback: GbSemanticTone.accent),
          );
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
        case 'QrCode':
          core = backend.buildQrCode(
            context,
            data: (props['data'] ?? props['value'] ?? _collectText(node.children)).toString(),
            size: _asDouble(props['size']) ?? 168.0,
            foregroundColor: GrassBagUiAdapter.resolveColor(props['color'], t),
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
        case 'SvgView':
          core = backend.buildSvg(
            context,
            svgMarkup: (props['svg'] ?? props['markup'] ?? _collectText(node.children)).toString(),
            height: _asDouble(props['height']) ?? 180.0,
          );
        case 'TtsBar':
          core = backend.buildTtsBar(
            context,
            text: (props['text'] ?? _collectText(node.children)).toString(),
            title: (props['title'] ?? '语音朗读').toString(),
          );
        case 'Chips':
          core = _buildChips(context, backend);
        case 'KvList':
          core = _buildKvList(context, t);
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
  // Layout & Navigation Primitives
  // ---------------------------------------------------------------------------

  Widget _buildNavigationStack(BuildContext context, GrassBagTokens t, Color? fg) {
    final navTitle = props['navigationTitle']?.toString() ??
        _findChildNavTitle(node.children);
    final toolbarNode = props['toolbar'];
    final searchCfg = props['searchable'];

    final body = _buildVStack(context, t, spacing: 12, fg: fg);
    if (navTitle == null && toolbarNode == null && searchCfg == null) {
      return body;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (navTitle != null || toolbarNode is ScriptingVNode)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Row(
              children: [
                if (navTitle != null)
                  Expanded(
                    child: Text(
                      navTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.3,
                        color: t.text,
                      ),
                    ),
                  )
                else
                  const Spacer(),
                if (toolbarNode is ScriptingVNode)
                  _renderChild(toolbarNode, fg: fg, inHorizontal: true),
              ],
            ),
          ),
        if (searchCfg is Map)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: GrassBagUiAdapter.of(context).buildSearchBar(
              context,
              value: (searchCfg['value'] ?? searchCfg['text'] ?? '').toString(),
              placeholder: (searchCfg['prompt'] ?? searchCfg['placeholder'] ?? '搜索…').toString(),
              onChanged: (v) => _fire(searchCfg['onChanged'] ?? searchCfg['onChange'], [v]),
            ),
          ),
        body,
      ],
    );
  }

  String? _findChildNavTitle(List<Object?> items) {
    for (final c in items) {
      if (c is ScriptingVNode) {
        final t = c.props['navigationTitle']?.toString();
        if (t != null && t.trim().isNotEmpty) return t.trim();
      }
    }
    return null;
  }

  Widget _buildNavigationLink(
    BuildContext context,
    GrassBagTokens t,
    GbUiRenderBackend backend,
    Color? fg,
  ) {
    final title = (props['title'] ?? _collectText(node.children)).toString();
    final subtitle = props['subtitle']?.toString();
    final iconName = (props['systemImage'] ?? props['icon'])?.toString();
    final dest = props['destination'];
    return backend.buildListTile(
      context,
      leading: iconName != null && iconName.isNotEmpty
          ? GrassBagSquircleIcon(
              icon: GrassBagUiAdapter.resolveIcon(iconName),
              color: GrassBagUiAdapter.resolveColor(props['tint'] ?? props['color'], t) ?? t.primary,
              size: 32,
              iconSize: 16,
            )
          : null,
      title: title.isNotEmpty ? title : '查看详情',
      subtitle: subtitle,
      showChevron: true,
      onTap: () {
        if (dest is ScriptingVNode) {
          onPushRoute(title.isNotEmpty ? title : '详情', dest);
        } else {
          final cb = _callbackProp(['action', 'onTap', 'onPress']);
          if (cb != null) _fire(cb);
        }
      },
    );
  }

  Widget _buildVStack(
    BuildContext context,
    GrassBagTokens t, {
    double? spacing,
    Color? fg,
  }) {
    final gap = spacing ?? _asDouble(props['spacing']) ?? 10.0;
    final align = _parseCrossAlign(props['alignment'], defaultStretch: true);
    final widgets = <Widget>[];
    for (final c in node.children) {
      if (c == null || c is bool) continue;
      if (widgets.isNotEmpty && gap > 0) widgets.add(SizedBox(height: gap));
      widgets.add(_renderChild(c, fg: fg));
    }
    return Column(
      crossAxisAlignment: align,
      mainAxisSize: MainAxisSize.min,
      children: widgets,
    );
  }

  Widget _buildHStack(BuildContext context, GrassBagTokens t, {Color? fg}) {
    final gap = _asDouble(props['spacing']) ?? 8.0;
    final align = _parseRowCrossAlign(props['alignment']);
    final hasSpacer = node.children.any((c) => c is ScriptingVNode && c.tag == 'Spacer');
    final children = <Widget>[];
    var nonSpacerCount = 0;

    for (final c in node.children) {
      if (c == null || c is bool) continue;
      if (c is ScriptingVNode && c.tag == 'Spacer') {
        children.add(const Spacer());
        continue;
      }
      if (nonSpacerCount > 0 && gap > 0) {
        children.add(SizedBox(width: gap));
      }
      nonSpacerCount++;
      final built = _renderChild(c, fg: fg, inHorizontal: true);
      final flexVal = c is ScriptingVNode ? (c.props['flex'] as num?)?.toInt() : null;
      if (flexVal != null && flexVal > 0) {
        children.add(Expanded(flex: flexVal, child: built));
      } else if (c is ScriptingVNode && _wantsFlexibleInRow(c)) {
        children.add(Flexible(child: built));
      } else {
        children.add(built);
      }
    }

    return Row(
      crossAxisAlignment: align,
      mainAxisSize: hasSpacer ? MainAxisSize.max : MainAxisSize.min,
      children: children,
    );
  }

  bool _wantsFlexibleInRow(ScriptingVNode child) {
    if (child.props['frame'] is Map &&
        (child.props['frame'] as Map)['maxWidth'] == double.infinity) {
      return true;
    }
    return const <String>{
      'Text',
      'VStack',
      'TextField',
      'SecureField',
      'SearchBar',
      'Slider',
      'ProgressView',
      'MetricCard',
      'Card',
      'Section',
    }.contains(child.tag);
  }

  Widget _buildZStack(BuildContext context, GrassBagTokens t, Color? fg) {
    final alignment = _parseAlignment(props['alignment']);
    return Stack(
      alignment: alignment,
      children: [
        for (final c in node.children)
          if (c != null && c is! bool) _renderChild(c, fg: fg),
      ],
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

  Widget _buildScrollView(BuildContext context, GrassBagTokens t, Color? fg) {
    final axes = (props['axes'] ?? props['axis'] ?? 'vertical').toString().toLowerCase();
    final isHorizontal = axes.contains('horizontal') || axes == 'x';
    if (isHorizontal) {
      return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        physics: const BouncingScrollPhysics(),
        child: _buildHStack(context, t, fg: fg),
      );
    }
    final maxH = _asDouble(props['height']);
    final content = _buildVStack(context, t, spacing: 10, fg: fg);
    if (maxH != null && maxH > 40) {
      return SizedBox(
        height: maxH,
        child: SingleChildScrollView(
          physics: const BouncingScrollPhysics(),
          child: content,
        ),
      );
    }
    return content;
  }

  Widget _buildListOrForm(BuildContext context, GrassBagTokens t, Color? fg) {
    final widgets = <Widget>[];
    final looseBuffer = <Widget>[];

    void flushLoose() {
      if (looseBuffer.isEmpty) return;
      if (widgets.isNotEmpty) widgets.add(const SizedBox(height: 12));
      widgets.add(
        GrassBagCard(
          borderRadius: 20,
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < looseBuffer.length; i++) ...[
                if (i > 0)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Divider(height: 1, thickness: 0.6, color: t.sep),
                  ),
                looseBuffer[i],
              ],
            ],
          ),
        ),
      );
      looseBuffer.clear();
    }

    for (final c in node.children) {
      if (c == null || c is bool) continue;
      if (c is ScriptingVNode &&
          (c.tag == 'Section' ||
              c.tag == 'Card' ||
              c.tag == 'HeroCard' ||
              c.tag == 'GroupBox' ||
              c.tag == 'DisclosureGroup')) {
        flushLoose();
        if (widgets.isNotEmpty) widgets.add(const SizedBox(height: 12));
        widgets.add(_renderChild(c, fg: fg));
      } else {
        looseBuffer.add(_renderChild(c, fg: fg));
      }
    }
    flushLoose();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: widgets,
    );
  }

  Widget _buildSectionOrCard(
    BuildContext context,
    GrassBagTokens t,
    GbUiRenderBackend backend,
    Color? fg,
  ) {
    final header = props['header'] ?? props['title'];
    final footer = props['footer'] ?? props['subtitle'];
    final children = <Widget>[];
    for (final c in node.children) {
      if (c == null || c is bool) continue;
      children.add(_renderChild(c, fg: fg));
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (header != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 0, 6, 7),
            child: header is ScriptingVNode
                ? _renderChild(header, fg: t.text2)
                : Text(
                    header.toString(),
                    style: TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: t.text3,
                    ),
                  ),
          ),
        backend.buildCard(
          context,
          borderRadius: _asDouble(props['cornerRadius']) ?? 20.0,
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < children.length; i++) ...[
                if (i > 0)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Divider(height: 1, thickness: 0.6, color: t.sep),
                  ),
                children[i],
              ],
            ],
          ),
        ),
        if (footer != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
            child: footer is ScriptingVNode
                ? _renderChild(footer, fg: t.text3)
                : Text(
                    footer.toString(),
                    style: TextStyle(fontSize: 11.5, height: 1.4, color: t.text3),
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
    final title = (props['title'] ?? props['label'] ?? '展开详情').toString();
    final subtitle = props['subtitle']?.toString();
    final iconName = (props['systemImage'] ?? props['icon'])?.toString();
    final expanded = _asBool(props['isExpanded'] ?? props['expanded']);
    return backend.buildDisclosure(
      context,
      title: title,
      subtitle: subtitle,
      icon: iconName != null ? GrassBagUiAdapter.resolveIcon(iconName) : null,
      initiallyExpanded: expanded,
      child: _buildVStack(context, t, spacing: 8, fg: fg),
    );
  }

  // ---------------------------------------------------------------------------
  // Typography, Media & Rich Widgets
  // ---------------------------------------------------------------------------

  Widget _buildText(BuildContext context, GrassBagTokens t, Color? fg) {
    final text = _collectText(node.children);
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

  TextStyle _resolveTextStyle(GrassBagTokens t, Color? fg) {
    double size = 14.0;
    FontWeight weight = FontWeight.w400;
    String? fontFamily;

    final rawFont = props['font'];
    if (rawFont is num) {
      size = rawFont.toDouble();
    } else if (rawFont is String) {
      switch (rawFont.trim().toLowerCase()) {
        case 'largetitle':
          size = 26;
          weight = FontWeight.w800;
        case 'title':
          size = 22;
          weight = FontWeight.w700;
        case 'title2':
          size = 19;
          weight = FontWeight.w700;
        case 'title3':
          size = 17;
          weight = FontWeight.w600;
        case 'headline':
          size = 15.5;
          weight = FontWeight.w700;
        case 'subheadline':
          size = 13.5;
          weight = FontWeight.w500;
        case 'callout':
          size = 14;
        case 'footnote':
          size = 12;
        case 'caption':
          size = 11.5;
        case 'caption2':
          size = 10.5;
        case 'monospaced' || 'mono':
          fontFamily = 'SF Mono';
      }
    } else if (rawFont is Map) {
      size = _asDouble(rawFont['size']) ?? size;
      if (rawFont['weight'] != null) {
        weight = _parseFontWeight(rawFont['weight'].toString(), weight);
      }
      if (rawFont['design']?.toString().toLowerCase() == 'monospaced') {
        fontFamily = 'SF Mono';
      }
    }

    if (props['fontWeight'] != null) {
      weight = _parseFontWeight(props['fontWeight'].toString(), weight);
    }
    if (_asBool(props['bold'])) weight = FontWeight.w700;
    if (_asBool(props['monospaced'])) fontFamily = 'SF Mono';

    return TextStyle(
      fontSize: size,
      fontWeight: weight,
      fontStyle: _asBool(props['italic']) ? FontStyle.italic : FontStyle.normal,
      decoration: _asBool(props['strikethrough'])
          ? TextDecoration.lineThrough
          : (_asBool(props['underline']) ? TextDecoration.underline : TextDecoration.none),
      fontFamily: fontFamily,
      fontFamilyFallback: fontFamily != null ? const ['Menlo', 'monospace'] : null,
      height: 1.4,
      color: fg ?? t.text,
    );
  }

  FontWeight _parseFontWeight(String raw, FontWeight fallback) {
    return switch (raw.trim().toLowerCase()) {
      'ultralight' || 'thin' => FontWeight.w200,
      'light' => FontWeight.w300,
      'regular' || 'normal' => FontWeight.w400,
      'medium' => FontWeight.w500,
      'semibold' => FontWeight.w600,
      'bold' => FontWeight.w700,
      'heavy' || 'black' => FontWeight.w800,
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
    final sysName = (props['systemName'] ?? props['systemImage'])?.toString();
    if (sysName != null && sysName.trim().isNotEmpty) {
      final sz = _asDouble(props['size']) ??
          (props['font'] is num ? (props['font'] as num).toDouble() : null) ??
          20.0;
      return Icon(
        GrassBagUiAdapter.resolveIcon(sysName),
        size: sz,
        color: fg ?? GrassBagUiAdapter.resolveColor(props['tint'], t) ?? t.primary,
      );
    }

    final url = (props['imageUrl'] ?? props['url'] ?? props['src'] ?? '').toString().trim();
    final w = _asDouble(props['width']);
    final h = _asDouble(props['height']) ?? 160.0;
    final radius = _asDouble(props['cornerRadius']) ?? 14.0;
    if (url.startsWith('http://') || url.startsWith('https://')) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: Image.network(
          url,
          width: w,
          height: h,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => Container(
            width: w ?? double.infinity,
            height: h,
            color: t.fill2,
            alignment: Alignment.center,
            child: Icon(CupertinoIcons.photo, color: t.text3),
          ),
        ),
      );
    }
    return Icon(CupertinoIcons.photo, size: 22, color: fg ?? t.text3);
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
    final role = (props['role'] ?? '').toString().toLowerCase();
    final style = (props['buttonStyle'] ?? props['variant'] ?? '').toString().toLowerCase();
    final title = props['title']?.toString() ?? props['label']?.toString();
    final sysImg = (props['systemImage'] ?? props['icon'])?.toString();
    final disabled = _asBool(props['disabled']);

    // Custom child layout button (e.g. <Button action={...}><HStack>...</HStack></Button>)
    final hasCustomVNodeChild = node.children.any((c) => c is ScriptingVNode && c.tag != 'Text');
    if (title == null && hasCustomVNodeChild) {
      final inner = _buildHStack(context, t, fg: fg);
      if (disabled) return Opacity(opacity: 0.48, child: inner);
      return GrassBagSpringTap(
        haptic: true,
        onTap: () => _fire(cb),
        child: inner,
      );
    }

    final labelText = (title ?? _collectText(node.children)).trim();
    final variant = switch (role == 'destructive' ? 'danger' : style) {
      'borderedprominent' || 'primary' || 'prominent' => GbButtonVariant.primary,
      'danger' || 'destructive' => GbButtonVariant.danger,
      'plain' || 'borderless' || 'ghost' => GbButtonVariant.ghost,
      _ => GbButtonVariant.secondary,
    };

    return backend.buildButton(
      context,
      label: labelText.isNotEmpty ? labelText : '操作',
      icon: sysImg != null && sysImg.isNotEmpty ? GrassBagUiAdapter.resolveIcon(sysImg) : null,
      variant: variant,
      height: _asDouble(props['height']) ?? 38.0,
      expanded: _asBool(props['expanded']),
      tier: tier,
      onTap: disabled ? null : () => _fire(cb),
    );
  }

  Widget _buildLink(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final title = (props['title'] ?? _collectText(node.children)).toString();
    final url = (props['destination'] ?? props['url'] ?? '').toString().trim();
    return backend.buildButton(
      context,
      label: title.isNotEmpty ? title : url,
      icon: CupertinoIcons.arrow_up_right_square,
      variant: GbButtonVariant.secondary,
      height: 36,
      tier: tier,
      onTap: url.startsWith('http')
          ? () => unawaited(GrassBagNativeBridge.instance.openExternalUrl(url))
          : null,
    );
  }

  Widget _buildToggle(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final title = (props['title'] ?? props['label'] ?? _collectText(node.children)).toString();
    final subtitle = props['subtitle']?.toString();
    final value = _asBool(props['value'] ?? props['isOn'] ?? props['checked']);
    final cb = _callbackProp(['onChanged', 'onChange', 'onValueChange']);
    final tint = GrassBagUiAdapter.resolveColor(props['tint'], t);

    final sw = backend.buildSwitch(
      context,
      value: value,
      activeColor: tint,
      tier: tier,
      onChanged: cb != null ? (next) => _fire(cb, [next]) : null,
    );

    if (title.trim().isEmpty) return sw;
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: t.text),
              ),
              if (subtitle != null && subtitle.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(subtitle, style: TextStyle(fontSize: 12, color: t.text3)),
                ),
            ],
          ),
        ),
        const SizedBox(width: 10),
        sw,
      ],
    );
  }

  Widget _buildTextField(BuildContext context, GbUiRenderBackend backend) {
    final isSecure = node.tag == 'SecureField';
    final isEditor = node.tag == 'TextEditor';
    final value = (props['value'] ?? props['text'] ?? '').toString();
    final label = props['title']?.toString() ?? props['label']?.toString();
    final prompt = (props['prompt'] ?? props['placeholder'] ?? label ?? '请输入…').toString();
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
      onChanged: (v) => _fire(onChange, [v]),
      onSubmitted: onSubmit != null ? (v) => _fire(onSubmit, [v]) : null,
    );
  }

  Widget _buildSearchBar(BuildContext context, GbUiRenderBackend backend) {
    final value = (props['value'] ?? props['text'] ?? '').toString();
    final placeholder = (props['placeholder'] ?? props['prompt'] ?? '搜索…').toString();
    final onChange = _callbackProp(['onChanged', 'onChange', 'onChangeText']);
    final onSubmit = _callbackProp(['onSubmit', 'onSubmitted']);
    return backend.buildSearchBar(
      context,
      value: value,
      placeholder: placeholder,
      onChanged: (v) => _fire(onChange, [v]),
      onSubmitted: onSubmit != null ? (v) => _fire(onSubmit, [v]) : null,
    );
  }

  Widget _buildSlider(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final min = _asDouble(props['min']) ?? 0.0;
    final max = _asDouble(props['max']) ?? 100.0;
    final safeMax = max > min ? max : min + 1.0;
    final val = (_asDouble(props['value']) ?? min).clamp(min, safeMax);
    final step = _asDouble(props['step']);
    final divisions = (step != null && step > 0) ? ((safeMax - min) / step).round().clamp(1, 200) : null;
    final label = (props['label'] ?? props['title'] ?? '').toString();
    final unit = (props['unit'] ?? '').toString();
    final cb = _callbackProp(['onChanged', 'onChange', 'onValueChange']);
    final tint = GrassBagUiAdapter.resolveColor(props['tint'] ?? props['color'], t);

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
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w500, color: t.text),
                  ),
                ),
                Text(
                  '${val == val.roundToDouble() ? val.round() : val.toStringAsFixed(1)}$unit',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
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
          onChanged: cb != null ? (next) => _fire(cb, [next]) : null,
        ),
      ],
    );
  }

  Widget _buildStepper(BuildContext context, GbUiRenderBackend backend) {
    final val = (props['value'] is num) ? (props['value'] as num) : (_asDouble(props['value']) ?? 0);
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
    final selected = (props['value'] ?? props['selection'] ?? '').toString();
    final style = (props['pickerStyle'] ?? props['style'] ?? 'menu').toString().toLowerCase();
    final cb = _callbackProp(['onChanged', 'onChange', 'onValueChange']);

    final options = <GbPickerOption>[];
    final rawOpts = props['options'];
    if (rawOpts is List) {
      for (final o in rawOpts) {
        if (o is Map) {
          final v = (o['value'] ?? o['tag'] ?? o['label'] ?? '').toString();
          final l = (o['label'] ?? o['title'] ?? v).toString();
          options.add(GbPickerOption(value: v, label: l));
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
          options.add(GbPickerOption(value: tagVal, label: label.isNotEmpty ? label : tagVal));
        }
      }
    }

    if (style == 'segmented' && options.isNotEmpty) {
      final idx = options.indexWhere((o) => o.value == selected);
      return backend.buildSegmentedControl(
        context,
        labels: [for (final o in options) o.label],
        selectedIndex: idx >= 0 ? idx : 0,
        tier: tier,
        onSelected: (nextIdx) {
          if (cb != null && nextIdx >= 0 && nextIdx < options.length) {
            final chosen = options[nextIdx].value;
            final maybeNum = num.tryParse(chosen);
            _fire(cb, [maybeNum ?? chosen]);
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
      onChanged: cb != null
          ? (next) {
              final maybeNum = num.tryParse(next);
              _fire(cb, [maybeNum ?? next]);
            }
          : null,
    );
  }

  Widget _buildSegmented(BuildContext context, GbUiRenderBackend backend) {
    final rawOpts = props['options'];
    final labels = rawOpts is List
        ? [for (final o in rawOpts) o.toString()]
        : const <String>[];
    if (labels.isEmpty) return const SizedBox.shrink();
    final rawVal = props['value'] ?? props['selectedIndex'] ?? 0;
    final idx = rawVal is num
        ? rawVal.toInt().clamp(0, labels.length - 1)
        : math.max(0, labels.indexOf(rawVal.toString()));
    final cb = _callbackProp(['onChanged', 'onChange', 'onSelected']);
    return backend.buildSegmentedControl(
      context,
      labels: labels,
      selectedIndex: idx,
      tier: tier,
      onSelected: (next) => _fire(cb, [next]),
    );
  }

  Widget _buildDatePicker(BuildContext context, GbUiRenderBackend backend) {
    final title = (props['title'] ?? props['label'] ?? '选择日期').toString();
    final mode = (props['displayedComponents'] ?? props['mode'] ?? 'date').toString();
    final rawVal = props['value'] ?? props['selection'];
    DateTime current;
    if (rawVal is num) {
      current = DateTime.fromMillisecondsSinceEpoch(rawVal.toInt());
    } else if (rawVal is String && rawVal.trim().isNotEmpty) {
      current = DateTime.tryParse(rawVal.trim()) ?? DateTime.now();
    } else {
      current = DateTime.now();
    }
    final cb = _callbackProp(['onChanged', 'onChange']);
    return backend.buildDatePicker(
      context,
      title: title,
      value: current,
      mode: mode,
      tier: tier,
      onChanged: cb != null
          ? (dt) => _fire(cb, [dt.toIso8601String()])
          : null,
    );
  }

  Widget _buildColorPicker(BuildContext context, GbUiRenderBackend backend) {
    final title = (props['title'] ?? props['label'] ?? '选择颜色').toString();
    final hex = (props['value'] ?? props['selection'] ?? '#007AFF').toString();
    final cb = _callbackProp(['onChanged', 'onChange']);
    return backend.buildColorPicker(
      context,
      title: title,
      hexColor: hex,
      onChanged: cb != null ? (next) => _fire(cb, [next]) : null,
    );
  }

  Widget _buildProgressView(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final val = _asDouble(props['value']);
    final total = _asDouble(props['total']) ?? 1.0;
    final label = (props['title'] ?? props['label'] ?? _collectText(node.children)).toString();
    if (val == null) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          CupertinoActivityIndicator(color: t.primary),
          if (label.isNotEmpty) ...[
            const SizedBox(width: 8),
            Text(label, style: TextStyle(fontSize: 13, color: t.text2)),
          ],
        ],
      );
    }
    final ratio = total > 0 ? (val / total).clamp(0.0, 1.0) : 0.0;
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
    final title = (props['title'] ?? props['label'] ?? '更多操作').toString();
    final sysImg = (props['systemImage'] ?? props['icon'] ?? 'ellipsis.circle').toString();
    final items = node.children.whereType<ScriptingVNode>().toList(growable: false);

    return backend.buildButton(
      context,
      label: title,
      icon: GrassBagUiAdapter.resolveIcon(sysImg),
      variant: GbButtonVariant.secondary,
      height: 36,
      tier: tier,
      onTap: () {
        unawaited(
          showGrassBagSheet<void>(
            context,
            title: title,
            bodyBuilder: (sheetCtx) {
              return GrassBagSheetSection(
                children: [
                  for (final item in items)
                    GrassBagListTile(
                      leading: item.props['systemImage'] != null || item.props['icon'] != null
                          ? Icon(
                              GrassBagUiAdapter.resolveIcon(
                                (item.props['systemImage'] ?? item.props['icon']).toString(),
                              ),
                              size: 18,
                              color: item.props['role'] == 'destructive' ? t.err : t.primary,
                            )
                          : null,
                      title: Text(
                        (item.props['title'] ?? item.props['label'] ?? _collectText(item.children))
                            .toString(),
                        style: TextStyle(
                          color: item.props['role'] == 'destructive' ? t.err : t.text,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      onTap: () {
                        Navigator.of(sheetCtx).pop();
                        final cb = item.props['action'] ??
                            item.props['onPress'] ??
                            item.props['onTap'];
                        _fire(cb);
                      },
                    ),
                ],
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildEmptyView(BuildContext context, GbUiRenderBackend backend) {
    final title = (props['title'] ?? '暂无内容').toString();
    final desc = (props['description'] ?? props['subtitle'])?.toString();
    final iconName = (props['systemImage'] ?? props['icon'] ?? 'tray').toString();
    final actionLabel = props['actionLabel']?.toString();
    final cb = _callbackProp(['onAction', 'action']);
    return backend.buildEmptyState(
      context,
      icon: GrassBagUiAdapter.resolveIcon(iconName),
      title: title,
      subtitle: desc,
      actionLabel: actionLabel,
      onAction: cb != null ? () => _fire(cb) : null,
      tier: tier,
    );
  }

  Widget _buildWebView(BuildContext context, GbUiRenderBackend backend) {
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
    final data = <GbChartDatum>[];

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

    // 2. SwiftUI / Scripting Charts marks: <BarMark>, <LineMark>, <AreaMark>, <SectorMark>
    void collectMarks(List<Object?> children) {
      for (final c in children) {
        if (c is! ScriptingVNode) continue;
        if (c.tag == 'BarMark' ||
            c.tag == 'LineMark' ||
            c.tag == 'AreaMark' ||
            c.tag == 'SectorMark') {
          if (kind.isEmpty) {
            kind = switch (c.tag) {
              'LineMark' => 'line',
              'AreaMark' => 'area',
              'SectorMark' => 'donut',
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

    if (data.isEmpty) collectMarks(node.children);

    return backend.buildChart(
      context,
      data: data,
      kind: kind.isNotEmpty ? kind : 'bar',
      title: props['title']?.toString(),
      height: _asDouble(props['height']) ?? 172.0,
      accent: GrassBagUiAdapter.resolveColor(props['tint'] ?? props['color'], t),
    );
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
    final fill = GrassBagUiAdapter.resolveColor(props['fill'] ?? props['color'], t) ?? fg;
    final stroke = GrassBagUiAdapter.resolveColor(props['stroke'], t);
    return backend.buildShape(
      context,
      kind: kind,
      width: _asDouble(props['width']),
      height: _asDouble(props['height']),
      cornerRadius: _asDouble(props['cornerRadius']) ?? 12.0,
      fillColor: fill,
      strokeColor: stroke,
      strokeWidth: _asDouble(props['strokeWidth']) ?? (stroke != null ? 1.5 : 0.0),
      child: node.children.isNotEmpty ? _buildVStack(context, t, spacing: 4) : null,
    );
  }

  // ---------------------------------------------------------------------------
  // GrassBag Flagship Extended Components
  // ---------------------------------------------------------------------------

  Widget _buildHeroCard(BuildContext context, GrassBagTokens t, GbUiRenderBackend backend) {
    final title = (props['title'] ?? '').toString();
    final subtitle = (props['subtitle'] ?? '').toString();
    final badge = props['badge']?.toString();
    final iconName = (props['icon'] ?? props['systemImage'] ?? 'sparkles').toString();
    final tone = _asTone(props['tone'], fallback: GbSemanticTone.accent);
    final accent = switch (tone) {
      GbSemanticTone.ok => t.ok,
      GbSemanticTone.warn => t.warn,
      GbSemanticTone.error => t.err,
      _ => t.primary,
    };

    return backend.buildCard(
      context,
      borderRadius: 22,
      padding: const EdgeInsets.all(16),
      elevated: true,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          GrassBagSquircleIcon(
            icon: GrassBagUiAdapter.resolveIcon(iconName),
            color: accent,
            size: 44,
            iconSize: 21,
            filled: true,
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
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.25,
                          color: t.text,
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
                    style: TextStyle(fontSize: 12.5, height: 1.42, color: t.text2),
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
    final selected = (props['value'] ?? props['selected'] ?? '').toString();
    final cb = _callbackProp(['onChanged', 'onChange', 'onSelected']);
    return backend.buildChipGroup(
      context,
      options: options,
      selected: selected,
      onSelected: (next) => _fire(cb, [next]),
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
  // SwiftUI-Style View Modifiers Pipeline
  // ---------------------------------------------------------------------------

  Widget _applyModifiers(BuildContext context, GrassBagTokens t, Widget child) {
    var w = child;

    // 1. padding
    final pad = _parseEdgeInsets(props['padding']);
    if (pad != null) {
      w = Padding(padding: pad, child: w);
    }

    // 2. frame
    final frame = props['frame'];
    if (frame is Map) {
      final width = _asDouble(frame['width']);
      final height = _asDouble(frame['height']);
      final minW = _asDouble(frame['minWidth']);
      final maxW = _asDouble(frame['maxWidth']);
      final minH = _asDouble(frame['minHeight']);
      final maxH = _asDouble(frame['maxHeight']);
      final align = frame['alignment'] != null ? _parseAlignment(frame['alignment']) : null;
      if (align != null) {
        w = Align(alignment: align, child: w);
      }
      if (width != null || height != null) {
        w = SizedBox(width: width, height: height, child: w);
      } else if (minW != null || maxW != null || minH != null || maxH != null) {
        w = ConstrainedBox(
          constraints: BoxConstraints(
            minWidth: minW ?? 0,
            maxWidth: (maxW != null && maxW.isFinite) ? maxW : double.infinity,
            minHeight: minH ?? 0,
            maxHeight: (maxH != null && maxH.isFinite) ? maxH : double.infinity,
          ),
          child: w,
        );
      }
    }

    // 3. background + cornerRadius + border + shadow
    final bgRaw = props['background'];
    final bgColor = bgRaw is String && bgRaw.toLowerCase() == 'card'
        ? t.card
        : GrassBagUiAdapter.resolveColor(bgRaw, t);
    final cornerRadius = _resolveCornerRadius();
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

    if (bgColor != null || borderWidth > 0 || shadows != null) {
      w = DecoratedBox(
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: cornerRadius != null ? BorderRadius.circular(cornerRadius) : null,
          border: borderWidth > 0 && borderColor != null
              ? Border.all(color: borderColor, width: borderWidth)
              : null,
          boxShadow: shadows,
        ),
        child: w,
      );
    }

    if (cornerRadius != null && cornerRadius > 0) {
      w = ClipRRect(borderRadius: BorderRadius.circular(cornerRadius), child: w);
    }

    // 4. opacity
    final opacity = _asDouble(props['opacity']);
    if (opacity != null && opacity < 1.0) {
      w = Opacity(opacity: opacity.clamp(0.0, 1.0), child: w);
    }

    // 5. disabled
    if (_asBool(props['disabled'])) {
      w = IgnorePointer(child: Opacity(opacity: 0.48, child: w));
    }

    // 6. onTapGesture
    final tapCb = _callbackProp(['onTapGesture']);
    if (tapCb != null) {
      w = GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _fire(tapCb),
        child: w,
      );
    }

    // 7. Inline sheet modifier: `sheet={{ isPresented, onDismiss, content: <Modal /> }}`
    final sheetCfg = props['sheet'];
    if (sheetCfg is Map && _asBool(sheetCfg['isPresented']) && sheetCfg['content'] is ScriptingVNode) {
      final onDismiss = sheetCfg['onDismiss'];
      final sheetNode = sheetCfg['content'] as ScriptingVNode;
      w = Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          w,
          const SizedBox(height: 12),
          GrassBagCard(
            borderRadius: 22,
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Text(
                      sheetCfg['title']?.toString() ?? '弹窗面板',
                      style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: t.text),
                    ),
                    const Spacer(),
                    GrassBagSecondaryGlassButton(
                      label: '关闭',
                      height: 30,
                      tier: tier,
                      onTap: () => _fire(onDismiss),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                _renderChild(sheetNode),
              ],
            ),
          ),
        ],
      );
    }

    return w;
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

  CrossAxisAlignment _parseCrossAlign(Object? raw, {bool defaultStretch = true}) {
    final s = raw?.toString().toLowerCase() ?? '';
    return switch (s) {
      'leading' || 'start' || 'left' => CrossAxisAlignment.start,
      'center' => CrossAxisAlignment.center,
      'trailing' || 'end' || 'right' => CrossAxisAlignment.end,
      _ => defaultStretch ? CrossAxisAlignment.stretch : CrossAxisAlignment.start,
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
    int activeIdx = _selectedIdx.clamp(0, tabs.length - 1);
    if (rawSel is num) {
      activeIdx = rawSel.toInt().clamp(0, tabs.length - 1);
    } else if (rawSel is String && rawSel.isNotEmpty) {
      final matched = tabs.indexWhere(
        (tab) => (tab.props['value'] ?? tab.props['tag'] ?? tab.props['title']).toString() == rawSel,
      );
      if (matched >= 0) activeIdx = matched;
    }

    final labels = [
      for (var i = 0; i < tabs.length; i++)
        (tabs[i].props['title'] ?? tabs[i].props['label'] ?? '标签 ${i + 1}').toString(),
    ];

    final onChange = widget.node.props['onChanged'] ?? widget.node.props['onTabIndexChanged'];
    final backend = GrassBagUiAdapter.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        backend.buildSegmentedControl(
          context,
          labels: labels,
          selectedIndex: activeIdx,
          tier: widget.tier,
          onSelected: (next) {
            setState(() => _selectedIdx = next);
            if (onChange is ScriptingCallable) {
              final nextVal = tabs[next].props['value'] ?? tabs[next].props['tag'] ?? next;
              unawaited(widget.engine.invokeCallback(onChange, [nextVal]));
            }
          },
        ),
        const SizedBox(height: 12),
        _ScNodeWidget(
          node: tabs[activeIdx],
          engine: widget.engine,
          tier: widget.tier,
          onPushRoute: widget.onPushRoute,
          onCopied: widget.onCopied,
        ),
      ],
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

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.value);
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
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return widget.backend.buildTextField(
      context,
      controller: _ctrl,
      label: widget.label,
      placeholder: widget.placeholder,
      maxLines: widget.maxLines,
      obscureText: widget.obscureText,
      onChanged: widget.onChanged,
      onSubmitted: widget.onSubmitted,
    );
  }
}
