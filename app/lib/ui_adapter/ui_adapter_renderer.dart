import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../theme/grassbag_glass.dart';
import '../theme/grassbag_theme.dart';
import '../ui/common/grassbag_sheets.dart';
import '../ui/sdui/sdui_renderer.dart';
import 'flutter_impeller_backend.dart';
import 'gb_rich_components.dart';
import 'ui_backend.dart';
import 'ui_expression.dart';
import 'ui_protocol.dart';

/// Callback dispatched when a declarative UI node triggers an action.
typedef GbUiActionCallback = FutureOr<String?> Function(GbUiAction action);

/// Unified declarative UI Renderer powered by GrassBag's decoupled [GbUiRenderBackend].
///
/// Renders ALL 28+ atomic & composite native primitives for both DSH SDUI panels and
/// user-authored Mini-Apps (`column`, `row`, `wrap`, `grid`, `spacer`, `divider`, `if`,
/// `for_each`, `card`, `section`, `tabs`, `list_tile`, `text`, `markdown`, `code_diff`,
/// `metric`, `kv_list`, `progress`, `badge`, `alert`, `table`, `chart`, `schema_form`,
/// `actions`, `button`, `switch`, `slider`, `segmented`, `text_field`, `chips`,
/// `empty_state`, `hero`).
class GbUiNodeRenderer extends StatelessWidget {
  const GbUiNodeRenderer({
    super.key,
    required this.node,
    required this.tier,
    required this.onAction,
    this.exprContext = const GbExpressionContext(),
    this.onStateChange,
    this.onCopied,
    this.depth = 0,
  });

  static const int maxDepth = 24;
  static const int maxForEachItems = 200;
  static const int maxImageCacheDimensionPx = 2048;

  final Map<String, dynamic> node;
  final GrassBagGlassTier tier;
  final GbUiActionCallback onAction;
  final GbExpressionContext exprContext;
  final void Function(String key, Object? value)? onStateChange;
  final ValueChanged<String>? onCopied;
  final int depth;

  static List<Map<String, dynamic>> _mapList(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final item in raw)
        if (item is Map) Map<String, dynamic>.from(item),
    ];
  }

  static GbSemanticTone _parseTone(String? raw) => switch (raw?.trim().toLowerCase()) {
        'good' || 'ok' || 'success' => GbSemanticTone.ok,
        'warn' || 'warning' => GbSemanticTone.warn,
        'bad' || 'danger' || 'error' => GbSemanticTone.error,
        'accent' || 'info' || 'primary' => GbSemanticTone.accent,
        'muted' => GbSemanticTone.muted,
        _ => GbSemanticTone.neutral,
      };

  static GbButtonVariant _parseButtonVariant(String? raw) => switch (raw?.trim().toLowerCase()) {
        'primary' => GbButtonVariant.primary,
        'danger' || 'destructive' => GbButtonVariant.danger,
        'ghost' || 'text' => GbButtonVariant.ghost,
        _ => GbButtonVariant.secondary,
      };

  @override
  Widget build(BuildContext context) {
    if (depth > maxDepth) {
      final t = GrassBagTokens.of(context);
      return Text('（嵌套层级超过上限）', style: TextStyle(fontSize: 12, color: t.text3));
    }
    final type = node['type']?.toString().trim().toLowerCase() ?? 'text';
    if (type != 'if' &&
        node.containsKey('when') &&
        !exprContext.resolveBool(node['when'], fallback: true)) {
      return const SizedBox.shrink();
    }
    final backend = GrassBagUiAdapter.of(context);

    return switch (type) {
      'column' || 'vstack' => _buildColumn(context),
      'row' || 'hstack' => _buildRow(context),
      'zstack' || 'stack' => _buildZStack(context),
      'scroll_view' || 'scrollview' => _buildScrollView(context),
      'list' || 'form' => _buildListOrForm(context),
      'wrap' => _buildWrap(context),
      'grid' => _buildGrid(context),
      'spacer' => SizedBox(
          height: exprContext.resolveDouble(node['height'] ?? node['size'], fallback: 10.0).clamp(0.0, 96.0),
          width: exprContext.resolveDouble(node['width'], fallback: 0.0).clamp(0.0, 96.0),
        ),
      'divider' => Divider(height: 16, thickness: 0.5, color: GrassBagTokens.of(context).sep),
      'if' => _buildIf(context),
      'for_each' => _buildForEach(context),
      'hero' => _buildHero(context, backend),
      'card' || 'section' => _GbCardSectionNode(
          node: node,
          tier: tier,
          exprContext: exprContext,
          onAction: onAction,
          onStateChange: onStateChange,
          onCopied: onCopied,
          depth: depth,
        ),
      'disclosure' || 'disclosure_group' => _buildDisclosure(context, backend),
      'tabs' || 'tab_view' => _GbTabsNode(
          node: node,
          tier: tier,
          exprContext: exprContext,
          onAction: onAction,
          onStateChange: onStateChange,
          onCopied: onCopied,
          depth: depth,
        ),
      'list_tile' || 'navigation_link' => _buildListTile(context, backend),
      'metric' => backend.buildMetric(
          context,
          label: exprContext.resolveString(node['label']),
          value: exprContext.resolveString(node['value'], fallback: '-'),
          delta: (node['delta'] ?? node['hint']) != null
              ? exprContext.resolveString(node['delta'] ?? node['hint'])
              : null,
          tone: _parseTone(exprContext.resolveString(node['tone'])),
        ),
      'badge' || 'tag' => backend.buildBadge(
          context,
          label: exprContext.resolveString(node['label'] ?? node['value']),
          tone: _parseTone(exprContext.resolveString(node['tone'])),
        ),
      'progress' || 'progress_view' => _buildProgress(context, backend),
      'gauge' => _buildGauge(context, backend),
      'stepper' => _buildStepper(context, backend),
      'picker' => _buildPicker(context, backend),
      'date_picker' => _buildDatePicker(context, backend),
      'color_picker' => _buildColorPicker(context, backend),
      'search_bar' => _buildSearchBar(context, backend),
      'sparkline' => _buildSparkline(context, backend),
      'chart' => _buildRichChart(context, backend),
      'timeline' => _buildTimeline(context, backend),
      'avatar' => _buildAvatar(context, backend),
      'qr_code' || 'qrcode' => backend.buildQrCode(
          context,
          data: exprContext.resolveString(node['data'] ?? node['value']),
          size: exprContext.resolveDouble(node['size'], fallback: 168.0).clamp(88.0, 300.0),
          caption: node['caption'] != null ? exprContext.resolveString(node['caption']) : null,
        ),
      'code_block' || 'code' => backend.buildCodeBlock(
          context,
          code: exprContext.resolveString(node['code'] ?? node['value']),
          language: exprContext.resolveString(node['language'] ?? node['lang']),
          onCopied: () => onCopied?.call('代码'),
        ),
      'shape' => _buildShape(context, backend),
      'image' || 'async_image' => _buildImage(context),
      'icon' => _buildIcon(context),
      'label' => _buildLabel(context),
      'link' => _buildLink(context, backend),
      'tts_bar' || 'audio_player' => backend.buildTtsBar(
          context,
          text: exprContext.resolveString(node['text'] ?? node['value']),
          title: exprContext.resolveString(node['title'], fallback: '语音朗读'),
        ),
      'webview' => backend.buildWebView(
          context,
          htmlOrUrl: exprContext.resolveString(node['url'] ?? node['html'] ?? node['value']),
          height: exprContext.resolveDouble(node['height'], fallback: 280.0),
          isUrl: node['url'] != null,
        ),
      'mermaid' => backend.buildMermaid(
          context,
          source: exprContext.resolveString(node['source'] ?? node['code'] ?? node['value']),
          height: exprContext.resolveDouble(node['height'], fallback: 240.0),
        ),
      'svg' => backend.buildSvg(
          context,
          svgMarkup: exprContext.resolveString(node['svg'] ?? node['markup'] ?? node['value']),
          height: exprContext.resolveDouble(node['height'], fallback: 180.0),
        ),
      'canvas' => backend.buildCanvas(
          context,
          commands: [
            if (node['commands'] is List)
              for (final cmd in node['commands'] as List)
                if (cmd is Map) Map<String, dynamic>.from(cmd),
          ],
          height: exprContext.resolveDouble(node['height'], fallback: 180.0),
          backgroundColor: GrassBagUiAdapter.resolveColor(node['background'], GrassBagTokens.of(context)),
        ),
      'data_table' => backend.buildDataTable(
          context,
          columns: [
            if (node['columns'] is List)
              for (final c in node['columns'] as List)
                if (c is Map)
                  GbTableColumn(
                    key: (c['key'] ?? c['title'] ?? '').toString(),
                    title: (c['title'] ?? c['label'] ?? c['key'] ?? '').toString(),
                  ),
          ],
          rows: [
            if (node['rows'] is List)
              for (final r in node['rows'] as List)
                if (r is Map) Map<String, Object?>.from(r),
          ],
          sortable: node['sortable'] != false,
        ),
      'live_activity' => backend.buildLiveActivity(
          context,
          title: exprContext.resolveString(node['title'], fallback: '实时活动'),
          subtitle: node['subtitle'] != null ? exprContext.resolveString(node['subtitle']) : null,
          leadingText: node['leading'] != null ? exprContext.resolveString(node['leading']) : null,
          trailingText: node['trailing'] != null ? exprContext.resolveString(node['trailing']) : null,
          badge: node['badge'] != null ? exprContext.resolveString(node['badge']) : null,
          progress: node['progress'] != null ? exprContext.resolveDouble(node['progress']) : null,
          accent: GrassBagUiAdapter.resolveColor(node['color'] ?? node['accent'], GrassBagTokens.of(context)),
          icon: GrassBagUiAdapter.resolveIcon(exprContext.resolveString(node['icon']), fallback: CupertinoIcons.sparkles),
          compact: node['compact'] == true,
        ),
      'gradient' => backend.buildGradient(
          context,
          colors: [
            if (node['colors'] is List)
              for (final c in node['colors'] as List)
                if (GrassBagUiAdapter.resolveColor(c, GrassBagTokens.of(context)) != null)
                  GrassBagUiAdapter.resolveColor(c, GrassBagTokens.of(context))!,
          ],
          kind: exprContext.resolveString(node['kind'], fallback: 'linear'),
          begin: GbGradientBox.parseUnitPoint(node['startPoint']),
          end: GbGradientBox.parseUnitPoint(node['endPoint'], fallback: Alignment.bottomRight),
          height: exprContext.resolveDouble(node['height'], fallback: 64.0),
          cornerRadius: exprContext.resolveDouble(node['cornerRadius'], fallback: 14.0),
        ),
      'timer_text' => backend.buildTimerText(
          context,
          targetDate: DateTime.tryParse(exprContext.resolveString(node['targetDate'])) ??
              DateTime.now().add(const Duration(minutes: 5)),
          mode: exprContext.resolveString(node['mode'], fallback: 'countdown'),
        ),
      'rating_stars' => backend.buildRatingStars(
          context,
          value: exprContext.resolveDouble(node['value'], fallback: 0).round(),
          max: exprContext.resolveDouble(node['max'], fallback: 5).round(),
          onChanged: node['bind'] != null
              ? (next) => onStateChange?.call(node['bind'].toString(), next)
              : null,
        ),
      'alert' || 'status_banner' => backend.buildAlert(
          context,
          title: node['title'] != null ? exprContext.resolveString(node['title']) : null,
          message: exprContext.resolveString(node['message'] ?? node['value']),
          tone: _parseTone(exprContext.resolveString(node['tone'], fallback: 'warn')),
        ),
      'empty_state' => backend.buildEmptyState(
          context,
          icon: GrassBagUiAdapter.resolveIcon(exprContext.resolveString(node['icon']),
              fallback: CupertinoIcons.cube_box),
          title: exprContext.resolveString(node['title'], fallback: '暂无内容'),
          subtitle: node['subtitle'] != null ? exprContext.resolveString(node['subtitle']) : null,
          actionLabel: node['actionLabel'] != null ? exprContext.resolveString(node['actionLabel']) : null,
          onAction: node['onAction'] != null || node['action'] != null
              ? () {
                  final act = GbUiAction.tryParse(node['onAction'] ?? node['action']);
                  if (act != null) unawaited(_dispatchResolvedAction(context, act));
                }
              : null,
          tier: tier,
        ),
      'switch' || 'toggle' => _buildSwitch(context, backend),
      'slider' => _buildSlider(context, backend),
      'segmented' => _buildSegmented(context, backend),
      'text_field' || 'secure_field' || 'text_editor' => _GbTextFieldNode(
          node: type == 'secure_field'
              ? {...node, 'obscure': true}
              : (type == 'text_editor' ? {...node, 'maxLines': node['maxLines'] ?? 6} : node),
          exprContext: exprContext,
          onStateChange: onStateChange,
          onSubmitAction: (act) => _dispatchResolvedAction(context, act),
        ),
      'chips' => _buildChips(context, backend),
      'button' => _buildButton(context, backend, node),
      'actions' => _buildActions(context, backend),
      'text' => _buildText(context),
      'markdown' || 'code_diff' || 'kv_list' || 'table' || 'schema_form' =>
        // Reuse battle-tested SDUI rich primitives with expression-resolved props!
        SduiNodeRenderer(
          node: _resolveLegacySduiNode(node),
          tier: tier,
          onAction: (actionId, payload) => onAction(
            GbUiAction(type: 'sdui_action', target: actionId, payload: payload),
          ),
          onCopied: onCopied,
          depth: depth,
        ),
      _ => _buildText(context),
    };
  }

  Map<String, dynamic> _resolveLegacySduiNode(Map<String, dynamic> raw) {
    final resolved = exprContext.resolve(raw, deep: true);
    return resolved is Map ? Map<String, dynamic>.from(resolved) : raw;
  }

  Future<void> _dispatchResolvedAction(BuildContext context, GbUiAction raw) =>
      dispatchResolvedAction(context, exprContext, raw, onAction);

  // One expression resolver and confirmation gate for both page backends.
  static Future<void> dispatchResolvedAction(BuildContext context,
      GbExpressionContext exprContext, GbUiAction raw, GbUiActionCallback onAction) async {
    final resolvedPayload = raw.payload != null
        ? Map<String, dynamic>.from(exprContext.resolve(raw.payload, deep: true) as Map)
        : null;
    final resolvedAction = GbUiAction(
      type: exprContext.resolveString(raw.type, fallback: raw.type),
      target: raw.target != null ? exprContext.resolveString(raw.target) : null,
      value: exprContext.resolve(raw.value, deep: true),
      payload: resolvedPayload,
      confirmTitle: raw.confirmTitle != null ? exprContext.resolveString(raw.confirmTitle) : null,
      confirmMessage: raw.confirmMessage != null ? exprContext.resolveString(raw.confirmMessage) : null,
      destructive: raw.destructive,
      steps: raw.steps,
    );
    if (resolvedAction.confirmMessage?.isNotEmpty == true ||
        resolvedAction.confirmTitle?.isNotEmpty == true) {
      final ok = await showGrassBagConfirmDialog(
        context,
        title: resolvedAction.confirmTitle ?? '确认操作',
        message: resolvedAction.confirmMessage?.isNotEmpty == true
            ? resolvedAction.confirmMessage! : '是否继续执行该操作？',
        confirmLabel: '确认',
        isDestructive: resolvedAction.destructive,
      );
      if (!ok || !context.mounted) return;
      // Consume only this confirmation. The controller still guards direct
      // invocation and every independently confirmed batch step.
      await onAction(GbUiAction(
        type: resolvedAction.type, target: resolvedAction.target,
        value: resolvedAction.value, payload: resolvedAction.payload,
        destructive: resolvedAction.destructive, steps: resolvedAction.steps,
      ));
      return;
    }
    await onAction(resolvedAction);
  }

  Widget _childWidget(Map<String, dynamic> child, {GbExpressionContext? ctxOverride}) {
    return GbUiNodeRenderer(
      node: child,
      tier: tier,
      onAction: onAction,
      exprContext: ctxOverride ?? exprContext,
      onStateChange: onStateChange,
      onCopied: onCopied,
      depth: depth + 1,
    );
  }

  Widget _buildColumn(BuildContext context) {
    final gap = exprContext.resolveDouble(node['gap'] ?? node['spacing'], fallback: 10.0).clamp(0.0, 64.0);
    final items = _mapList(node['children']);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < items.length; i++) ...[
          if (i > 0) SizedBox(height: gap),
          _childWidget(items[i]),
        ],
      ],
    );
  }

  Widget _buildRow(BuildContext context) {
    final gap = exprContext.resolveDouble(node['gap'] ?? node['spacing'], fallback: 10.0).clamp(0.0, 64.0);
    final items = _mapList(node['children']);
    if (items.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (ctx, box) {
        final availW = box.maxWidth.isFinite ? box.maxWidth : MediaQuery.sizeOf(ctx).width;
        // Anti-squish auto-reflow: never squeeze 3+ cards into < 110pt each!
        final perItemMin = items.length >= 3 ? 118.0 : 120.0;
        if (items.length >= 2 && (availW - gap * (items.length - 1)) / items.length < perItemMin) {
          final cols = availW >= 260.0 ? 2 : 1;
          final rows = <Widget>[];
          for (var i = 0; i < items.length; i += cols) {
            if (i > 0) rows.add(SizedBox(height: gap));
            if (cols == 1 || i + 1 >= items.length) {
              rows.add(_childWidget(items[i]));
            } else {
              rows.add(
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(child: _childWidget(items[i])),
                    SizedBox(width: gap),
                    Expanded(child: _childWidget(items[i + 1])),
                  ],
                ),
              );
            }
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: rows,
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < items.length; i++) ...[
              if (i > 0) SizedBox(width: gap),
              Expanded(
                flex: (items[i]['flex'] as num?)?.toInt().clamp(1, 6) ?? 1,
                child: _childWidget(items[i]),
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _buildWrap(BuildContext context) {
    final spacing = exprContext.resolveDouble(node['gap'] ?? node['spacing'], fallback: 8.0).clamp(0.0, 48.0);
    final runSpacing = exprContext.resolveDouble(node['runSpacing'], fallback: spacing).clamp(0.0, 48.0);
    final items = _mapList(node['children']);
    return Wrap(
      spacing: spacing,
      runSpacing: runSpacing,
      children: [for (final item in items) _childWidget(item)],
    );
  }

  Widget _buildGrid(BuildContext context) {
    final gap = exprContext.resolveDouble(node['gap'] ?? node['spacing'], fallback: 10.0).clamp(0.0, 48.0);
    final requestedCols = exprContext.resolveInt(node['columns'], fallback: 2).clamp(1, 4);
    final items = _mapList(node['children']);
    if (items.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (_, box) {
        final availW = box.maxWidth.isFinite ? box.maxWidth : 360.0;
        final cols = math.max(1, math.min(requestedCols, (availW / 148.0).floor().clamp(1, 4)));
        final rows = <Widget>[];
        for (var i = 0; i < items.length; i += cols) {
          if (i > 0) rows.add(SizedBox(height: gap));
          rows.add(
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var c = 0; c < cols; c++) ...[
                  if (c > 0) SizedBox(width: gap),
                  Expanded(
                    child: (i + c < items.length)
                        ? _childWidget(items[i + c])
                        : const SizedBox.shrink(),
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

  Widget _buildIf(BuildContext context) {
    final cond = exprContext.resolveBool(node['condition'] ?? node['test'] ?? node['when']);
    final branch = cond ? node['then'] : node['else'];
    if (branch is Map) {
      return _childWidget(Map<String, dynamic>.from(branch));
    }
    if (cond && node['children'] is List) {
      return _buildColumn(context);
    }
    return const SizedBox.shrink();
  }

  Widget _buildForEach(BuildContext context) {
    final rawItems = exprContext.resolve(node['items']);
    final template = node['template'] ?? node['itemTemplate'] ?? node['item'];
    if (rawItems is! List || rawItems.isEmpty) {
      final emptyNode = node['empty'];
      if (emptyNode is Map) {
        return _childWidget(Map<String, dynamic>.from(emptyNode));
      }
      final emptyText = exprContext.resolveString(node['emptyText']);
      if (emptyText.isNotEmpty) {
        final t = GrassBagTokens.of(context);
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 8),
          child: Text(
            emptyText,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 13, color: t.text3),
          ),
        );
      }
      return const SizedBox.shrink();
    }
    if (template is! Map) return const SizedBox.shrink();
    final gap = exprContext.resolveDouble(node['gap'] ?? node['spacing'], fallback: 8.0).clamp(0.0, 48.0);
    final requestedMax = exprContext.resolveInt(
      node['maxItems'] ?? node['limit'],
      fallback: maxForEachItems,
    );
    final effectiveMax = requestedMax.clamp(1, maxForEachItems);
    final renderCount = math.min(rawItems.length, effectiveMax);
    final truncatedCount = rawItems.length - renderCount;
    final tplMap = Map<String, dynamic>.from(template);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < renderCount; i++) ...[
          if (i > 0) SizedBox(height: gap),
          _childWidget(tplMap, ctxOverride: exprContext.withLoop(item: rawItems[i], index: i)),
        ],
        if (truncatedCount > 0) ...[
          if (renderCount > 0) SizedBox(height: gap),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 8),
            child: Text(
              '列表条目过多，已安全截断，仅展示前 $renderCount 项（已省略 $truncatedCount 项）',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: GrassBagTokens.of(context).text3),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildHero(BuildContext context, GbUiRenderBackend backend) {
    final t = GrassBagTokens.of(context);
    final title = exprContext.resolveString(node['title']);
    final subtitle = exprContext.resolveString(node['subtitle']);
    final badge = exprContext.resolveString(node['badge']);
    final icon = GrassBagUiAdapter.resolveIcon(exprContext.resolveString(node['icon']));
    final tone = _parseTone(exprContext.resolveString(node['tone'], fallback: 'accent'));
    final color = FlutterImpellerUiBackend.toneColor(t, tone);
    return backend.buildCard(
      context,
      borderRadius: 22,
      padding: const EdgeInsets.all(16),
      child: Row(
        children: [
          GrassBagSquircleIcon(
            icon: icon,
            color: color,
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
                    Flexible(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.25,
                          color: t.text,
                        ),
                      ),
                    ),
                    if (badge.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      backend.buildBadge(context, label: badge, tone: tone),
                    ],
                  ],
                ),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, height: 1.38, color: t.text2),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildListTile(BuildContext context, GbUiRenderBackend backend) {
    final t = GrassBagTokens.of(context);
    final title = exprContext.resolveString(node['title']);
    final subtitle = exprContext.resolveString(node['subtitle']);
    final iconName = exprContext.resolveString(node['icon']);
    final tone = _parseTone(exprContext.resolveString(node['tone'], fallback: 'accent'));
    final trailingText = exprContext.resolveString(node['trailingText']);
    final act = GbUiAction.tryParse(node['onTap'] ?? node['action']);
    final Widget? leading = iconName.isNotEmpty
        ? GrassBagSquircleIcon(
            icon: GrassBagUiAdapter.resolveIcon(iconName),
            color: FlutterImpellerUiBackend.toneColor(t, tone),
            size: 34,
            iconSize: 16,
          )
        : null;
    Widget? trailing;
    if (node['trailing'] is Map) {
      trailing = _childWidget(Map<String, dynamic>.from(node['trailing'] as Map));
    } else if (trailingText.isNotEmpty) {
      trailing = Text(
        trailingText,
        style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: t.text3),
      );
    }
    return backend.buildListTile(
      context,
      leading: leading,
      title: title,
      subtitle: subtitle.isNotEmpty ? subtitle : null,
      trailing: trailing,
      showChevron: node['showChevron'] == true || (act != null && trailing == null),
      onTap: act != null ? () => unawaited(_dispatchResolvedAction(context, act)) : null,
    );
  }

  Widget _buildSwitch(BuildContext context, GbUiRenderBackend backend) {
    final bindKey = node['bind']?.toString().trim() ?? '';
    final label = exprContext.resolveString(node['label'] ?? node['title']);
    final subtitle = exprContext.resolveString(node['subtitle']);
    final currentVal = bindKey.isNotEmpty
        ? GbExpressionContext.isTruthy(exprContext.state[bindKey])
        : exprContext.resolveBool(node['value']);
    final act = GbUiAction.tryParse(node['onChange'] ?? node['action']);
    final toggleWidget = backend.buildSwitch(
      context,
      value: currentVal,
      tier: tier,
      onChanged: (next) {
        if (bindKey.isNotEmpty) onStateChange?.call(bindKey, next);
        if (act != null) {
          unawaited(_dispatchResolvedAction(
            context,
            GbUiAction(
              type: act.type,
              target: act.target ?? bindKey,
              value: next,
              payload: {...?act.payload, 'value': next},
              confirmTitle: act.confirmTitle,
              confirmMessage: act.confirmMessage,
              destructive: act.destructive,
              steps: act.steps,
            ),
          ));
        }
      },
    );
    if (label.isEmpty) return toggleWidget;
    return backend.buildListTile(
      context,
      title: label,
      subtitle: subtitle.isNotEmpty ? subtitle : null,
      trailing: toggleWidget,
      onTap: () {
        final next = !currentVal;
        if (bindKey.isNotEmpty) onStateChange?.call(bindKey, next);
      },
    );
  }

  Widget _buildSlider(BuildContext context, GbUiRenderBackend backend) {
    final t = GrassBagTokens.of(context);
    final bindKey = node['bind']?.toString().trim() ?? '';
    final label = exprContext.resolveString(node['label'] ?? node['title']);
    final unit = exprContext.resolveString(node['unit']);
    final minV = exprContext.resolveDouble(node['min'], fallback: 0.0);
    final maxV = exprContext.resolveDouble(node['max'], fallback: 100.0);
    final div = node['divisions'] != null ? exprContext.resolveInt(node['divisions']) : null;
    final rawVal = bindKey.isNotEmpty
        ? exprContext.resolveDouble(exprContext.state[bindKey], fallback: minV)
        : exprContext.resolveDouble(node['value'], fallback: minV);
    final val = rawVal.clamp(minV, maxV > minV ? maxV : minV + 1.0);
    final formatted = (val == val.roundToDouble() ? val.round().toString() : val.toStringAsFixed(1)) + unit;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (label.isNotEmpty)
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.text),
                ),
              ),
              Text(
                formatted,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: t.primary,
                ),
              ),
            ],
          ),
        backend.buildSlider(
          context,
          value: val,
          min: minV,
          max: maxV > minV ? maxV : minV + 1.0,
          divisions: (div != null && div > 0) ? div : null,
          tier: tier,
          onChanged: (next) {
            if (bindKey.isNotEmpty) onStateChange?.call(bindKey, next);
          },
        ),
      ],
    );
  }

  Widget _buildSegmented(BuildContext context, GbUiRenderBackend backend) {
    final bindKey = node['bind']?.toString().trim() ?? '';
    final rawOptions = node['options'] ?? node['labels'];
    final labels = <String>[];
    final values = <String>[];
    if (rawOptions is List) {
      for (final opt in rawOptions) {
        if (opt is Map) {
          final lbl = exprContext.resolveString(opt['label'] ?? opt['value']);
          final val = exprContext.resolveString(opt['value'] ?? opt['label']);
          if (lbl.isNotEmpty) {
            labels.add(lbl);
            values.add(val);
          }
        } else {
          final s = exprContext.resolveString(opt);
          if (s.isNotEmpty) {
            labels.add(s);
            values.add(s);
          }
        }
      }
    }
    if (labels.isEmpty) return const SizedBox.shrink();
    final rawStateVal = bindKey.isNotEmpty ? exprContext.state[bindKey] : exprContext.resolve(node['value']);
    final isIndexMode = rawStateVal is int || node['valueMode']?.toString() == 'index';
    final int selectedIdx;
    if (isIndexMode) {
      final numIdx = rawStateVal is num
          ? rawStateVal.toInt()
          : int.tryParse(rawStateVal?.toString() ?? '') ?? 0;
      selectedIdx = numIdx.clamp(0, labels.length - 1);
    } else {
      final curVal = rawStateVal?.toString() ?? values.first;
      final idx = values.indexOf(curVal);
      selectedIdx = idx >= 0 ? idx : 0;
    }
    return backend.buildSegmentedControl(
      context,
      labels: labels,
      selectedIndex: selectedIdx,
      tier: tier,
      height: exprContext.resolveDouble(node['height'], fallback: 38.0),
      onSelected: (nextIdx) {
        final Object nextVal = isIndexMode ? nextIdx : values[nextIdx];
        if (bindKey.isNotEmpty) onStateChange?.call(bindKey, nextVal);
        final act = GbUiAction.tryParse(node['onChange']);
        if (act != null) {
          unawaited(_dispatchResolvedAction(
            context,
            GbUiAction(
              type: act.type,
              target: act.target ?? bindKey,
              value: nextVal,
              payload: {...?act.payload, 'value': nextVal, 'index': nextIdx},
              confirmTitle: act.confirmTitle,
              confirmMessage: act.confirmMessage,
              destructive: act.destructive,
              steps: act.steps,
            ),
          ));
        }
      },
    );
  }

  Widget _buildChips(BuildContext context, GbUiRenderBackend backend) {
    final bindKey = node['bind']?.toString().trim() ?? '';
    final rawOptions = node['options'];
    final opts = rawOptions is List
        ? [for (final o in rawOptions) exprContext.resolveString(o)].where((s) => s.isNotEmpty).toList()
        : const <String>[];
    if (opts.isEmpty) return const SizedBox.shrink();
    final cur = bindKey.isNotEmpty
        ? exprContext.state[bindKey]?.toString() ?? opts.first
        : exprContext.resolveString(node['value'], fallback: opts.first);
    return backend.buildChipGroup(
      context,
      options: opts,
      selected: cur,
      onSelected: (next) {
        if (bindKey.isNotEmpty) onStateChange?.call(bindKey, next);
      },
    );
  }

  Widget _buildButton(
    BuildContext context,
    GbUiRenderBackend backend,
    Map<String, dynamic> spec, {
    bool expanded = false,
  }) {
    final label = exprContext.resolveString(spec['label'], fallback: '执行');
    final iconName = exprContext.resolveString(spec['icon']);
    final variant = _parseButtonVariant(exprContext.resolveString(spec['style'] ?? spec['variant']));
    final act = GbUiAction.tryParse(spec['action'] ?? spec['onTap'] ?? spec);
    return backend.buildButton(
      context,
      label: label,
      icon: iconName.isNotEmpty ? GrassBagUiAdapter.resolveIcon(iconName) : null,
      variant: variant,
      height: exprContext.resolveDouble(spec['height'], fallback: 38.0),
      expanded: expanded || spec['fullWidth'] == true || spec['expanded'] == true,
      tier: tier,
      onTap: act != null ? () => unawaited(_dispatchResolvedAction(context, act)) : null,
    );
  }

  Widget _buildActions(BuildContext context, GbUiRenderBackend backend) {
    final items = _mapList(node['items']);
    if (items.isEmpty) return const SizedBox.shrink();
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (final item in items) _buildButton(context, backend, item),
      ],
    );
  }

  Widget _buildText(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final val = exprContext.resolveString(node['value'] ?? node['text']);
    final style = exprContext.resolveString(node['style'], fallback: 'body');
    final tone = FlutterImpellerUiBackend.toneColor(
      t,
      _parseTone(exprContext.resolveString(node['tone'])),
    );
    return Text(
      val,
      style: TextStyle(
        fontSize: switch (style) {
          'headline' => 18.5,
          'title' => 16.0,
          'subtitle' => 13.0,
          'caption' => 12.0,
          'mono' => 12.5,
          _ => 14.0,
        },
        fontWeight: switch (style) {
          'headline' => FontWeight.w700,
          'title' => FontWeight.w600,
          _ => FontWeight.w400,
        },
        fontFamily: style == 'mono' ? 'SF Mono' : null,
        fontFamilyFallback: style == 'mono' ? const ['Menlo', 'monospace'] : null,
        height: 1.48,
        color: tone,
      ),
    );
  }

  Widget _buildZStack(BuildContext context) {
    final items = _mapList(node['children']);
    if (items.isEmpty) return const SizedBox.shrink();
    return Stack(
      alignment: Alignment.center,
      children: [for (final item in items) _childWidget(item)],
    );
  }

  Widget _buildScrollView(BuildContext context) {
    final horizontal = exprContext.resolveString(node['axes'] ?? node['axis']).toLowerCase() == 'horizontal';
    final items = _mapList(node['children']);
    final gap = exprContext.resolveDouble(node['gap'] ?? node['spacing'], fallback: 10.0).clamp(0.0, 48.0);
    if (horizontal) {
      return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        physics: const BouncingScrollPhysics(),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < items.length; i++) ...[
              if (i > 0) SizedBox(width: gap),
              _childWidget(items[i]),
            ],
          ],
        ),
      );
    }
    return _buildColumn(context);
  }

  Widget _buildListOrForm(BuildContext context) {
    final items = _mapList(node['children']);
    if (items.isEmpty) return const SizedBox.shrink();
    return GrassBagGroupedSection(
      header: node['header'] != null ? exprContext.resolveString(node['header']) : null,
      footer: node['footer'] != null ? exprContext.resolveString(node['footer']) : null,
      children: [for (final item in items) _childWidget(item)],
    );
  }

  Widget _buildDisclosure(BuildContext context, GbUiRenderBackend backend) {
    final title = exprContext.resolveString(node['title'] ?? node['label'], fallback: '展开详情');
    final subtitle = exprContext.resolveString(node['subtitle']);
    final iconName = exprContext.resolveString(node['icon']);
    final items = _mapList(node['children']);
    final singleChild = node['child'] is Map ? Map<String, dynamic>.from(node['child'] as Map) : null;
    final inner = singleChild != null
        ? _childWidget(singleChild)
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < items.length; i++) ...[
                if (i > 0) const SizedBox(height: 8),
                _childWidget(items[i]),
              ],
            ],
          );
    return backend.buildDisclosure(
      context,
      title: title,
      subtitle: subtitle.isNotEmpty ? subtitle : null,
      icon: iconName.isNotEmpty ? GrassBagUiAdapter.resolveIcon(iconName) : null,
      initiallyExpanded: node['expanded'] == true,
      child: inner,
    );
  }

  Widget _buildProgress(BuildContext context, GbUiRenderBackend backend) {
    final style = exprContext.resolveString(node['style']).toLowerCase();
    if (style == 'circular' || (node['value'] == null && style != 'linear')) {
      final t = GrassBagTokens.of(context);
      final label = exprContext.resolveString(node['label']);
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          GrassBagActivityIndicator(radius: 9, color: t.primary),
          if (label.isNotEmpty) ...[
            const SizedBox(width: 8),
            Text(label, style: TextStyle(fontSize: 13, color: t.text2)),
          ],
        ],
      );
    }
    final v = exprContext.resolveDouble(node['value']);
    final m = exprContext.resolveDouble(node['max'], fallback: 100.0);
    return backend.buildProgress(
      context,
      ratio: m <= 0 ? 0.0 : (v / m).clamp(0.0, 1.0),
      label: node['label'] != null ? exprContext.resolveString(node['label']) : null,
      tone: _parseTone(exprContext.resolveString(node['tone'])),
    );
  }

  Widget _buildGauge(BuildContext context, GbUiRenderBackend backend) {
    final t = GrassBagTokens.of(context);
    final v = exprContext.resolveDouble(node['value']);
    final minV = exprContext.resolveDouble(node['min'], fallback: 0.0);
    final maxV = exprContext.resolveDouble(node['max'], fallback: 100.0);
    final tone = _parseTone(exprContext.resolveString(node['tone'], fallback: 'accent'));
    final color = GrassBagUiAdapter.resolveColor(node['color'], t) ??
        FlutterImpellerUiBackend.toneColor(t, tone);
    return backend.buildGauge(
      context,
      value: v,
      min: minV,
      max: maxV,
      label: node['label'] != null ? exprContext.resolveString(node['label']) : null,
      currentValueLabel: node['currentValueLabel'] != null
          ? exprContext.resolveString(node['currentValueLabel'])
          : null,
      minLabel: node['minLabel'] != null ? exprContext.resolveString(node['minLabel']) : null,
      maxLabel: node['maxLabel'] != null ? exprContext.resolveString(node['maxLabel']) : null,
      color: color,
      size: exprContext.resolveDouble(node['size'], fallback: 82.0).clamp(52.0, 140.0),
      linear: exprContext.resolveString(node['style']).toLowerCase() == 'linear',
    );
  }

  Widget _buildStepper(BuildContext context, GbUiRenderBackend backend) {
    final bindKey = node['bind']?.toString().trim() ?? '';
    final minV = exprContext.resolveDouble(node['min'], fallback: 0);
    final maxV = exprContext.resolveDouble(node['max'], fallback: 100);
    final stepV = exprContext.resolveDouble(node['step'], fallback: 1);
    final cur = bindKey.isNotEmpty
        ? exprContext.resolveDouble(exprContext.state[bindKey], fallback: minV)
        : exprContext.resolveDouble(node['value'], fallback: minV);
    return backend.buildStepper(
      context,
      value: cur == cur.roundToDouble() ? cur.round() : cur,
      min: minV == minV.roundToDouble() ? minV.round() : minV,
      max: maxV == maxV.roundToDouble() ? maxV.round() : maxV,
      step: stepV == stepV.roundToDouble() ? stepV.round() : stepV,
      label: node['label'] != null || node['title'] != null
          ? exprContext.resolveString(node['label'] ?? node['title'])
          : null,
      unit: exprContext.resolveString(node['unit']),
      onChanged: (next) {
        if (bindKey.isNotEmpty) onStateChange?.call(bindKey, next);
      },
    );
  }

  Widget _buildPicker(BuildContext context, GbUiRenderBackend backend) {
    final bindKey = node['bind']?.toString().trim() ?? '';
    final rawOpts = node['options'];
    final opts = <GbPickerOption>[];
    if (rawOpts is List) {
      for (final o in rawOpts) {
        if (o is Map) {
          final val = exprContext.resolveString(o['value'] ?? o['label']);
          final lbl = exprContext.resolveString(o['label'] ?? o['value']);
          if (lbl.isNotEmpty) {
            opts.add(
              GbPickerOption(
                value: val,
                label: lbl,
                subtitle: o['subtitle'] != null ? exprContext.resolveString(o['subtitle']) : null,
                icon: o['icon'] != null
                    ? GrassBagUiAdapter.resolveIcon(exprContext.resolveString(o['icon']))
                    : null,
              ),
            );
          }
        } else {
          final s = exprContext.resolveString(o);
          if (s.isNotEmpty) opts.add(GbPickerOption(value: s, label: s));
        }
      }
    }
    if (opts.isEmpty) return const SizedBox.shrink();
    final cur = bindKey.isNotEmpty
        ? (exprContext.state[bindKey]?.toString() ?? opts.first.value)
        : exprContext.resolveString(node['value'], fallback: opts.first.value);
    return backend.buildPicker(
      context,
      title: node['title'] != null || node['label'] != null
          ? exprContext.resolveString(node['title'] ?? node['label'])
          : null,
      options: opts,
      selectedValue: cur,
      style: exprContext.resolveString(node['style'] ?? node['pickerStyle'], fallback: 'menu'),
      tier: tier,
      onChanged: (next) {
        if (bindKey.isNotEmpty) onStateChange?.call(bindKey, next);
      },
    );
  }

  Widget _buildDatePicker(BuildContext context, GbUiRenderBackend backend) {
    final bindKey = node['bind']?.toString().trim() ?? '';
    final rawVal = bindKey.isNotEmpty ? exprContext.state[bindKey] : exprContext.resolve(node['value']);
    final dt = DateTime.tryParse(rawVal?.toString() ?? '') ?? DateTime.now();
    return backend.buildDatePicker(
      context,
      title: node['title'] != null || node['label'] != null
          ? exprContext.resolveString(node['title'] ?? node['label'])
          : null,
      value: dt,
      mode: exprContext.resolveString(node['mode'], fallback: 'date'),
      tier: tier,
      onChanged: (next) {
        if (bindKey.isNotEmpty) onStateChange?.call(bindKey, next.toIso8601String());
      },
    );
  }

  Widget _buildColorPicker(BuildContext context, GbUiRenderBackend backend) {
    final bindKey = node['bind']?.toString().trim() ?? '';
    final cur = bindKey.isNotEmpty
        ? (exprContext.state[bindKey]?.toString() ?? '#14B8A6')
        : exprContext.resolveString(node['value'], fallback: '#14B8A6');
    return backend.buildColorPicker(
      context,
      title: node['title'] != null || node['label'] != null
          ? exprContext.resolveString(node['title'] ?? node['label'])
          : null,
      hexColor: cur,
      onChanged: (hex) {
        if (bindKey.isNotEmpty) onStateChange?.call(bindKey, hex);
      },
    );
  }

  Widget _buildSearchBar(BuildContext context, GbUiRenderBackend backend) {
    final bindKey = node['bind']?.toString().trim() ?? '';
    final cur = bindKey.isNotEmpty
        ? (exprContext.state[bindKey]?.toString() ?? '')
        : exprContext.resolveString(node['value']);
    return backend.buildSearchBar(
      context,
      value: cur,
      placeholder: exprContext.resolveString(node['placeholder'], fallback: '搜索…'),
      onChanged: (v) {
        if (bindKey.isNotEmpty) onStateChange?.call(bindKey, v);
      },
    );
  }

  Widget _buildSparkline(BuildContext context, GbUiRenderBackend backend) {
    final t = GrassBagTokens.of(context);
    final raw = exprContext.resolve(node['values'] ?? node['data']);
    final vals = <double>[
      if (raw is List)
        for (final item in raw) exprContext.resolveDouble(item),
    ];
    return backend.buildSparkline(
      context,
      values: vals,
      color: GrassBagUiAdapter.resolveColor(node['color'], t),
      height: exprContext.resolveDouble(node['height'], fallback: 48.0).clamp(24.0, 140.0),
      filled: node['filled'] != false,
    );
  }

  Widget _buildRichChart(BuildContext context, GbUiRenderBackend backend) {
    final t = GrassBagTokens.of(context);
    final rawData = exprContext.resolve(node['data'] ?? node['series'] ?? node['points']);
    final data = <GbChartDatum>[];
    if (rawData is List) {
      for (var i = 0; i < rawData.length; i++) {
        final item = rawData[i];
        if (item is Map) {
          data.add(
            GbChartDatum(
              label: exprContext.resolveString(item['label'] ?? item['x'] ?? '${i + 1}'),
              value: exprContext.resolveDouble(item['value'] ?? item['y']),
              color: GrassBagUiAdapter.resolveColor(item['color'], t),
            ),
          );
        } else if (item is num) {
          data.add(GbChartDatum(label: '${i + 1}', value: item.toDouble()));
        }
      }
    }
    if (data.isEmpty) {
      return SduiNodeRenderer(
        node: _resolveLegacySduiNode(node),
        tier: tier,
        onAction: (actionId, payload) => onAction(
          GbUiAction(type: 'sdui_action', target: actionId, payload: payload),
        ),
        onCopied: onCopied,
        depth: depth,
      );
    }
    return backend.buildChart(
      context,
      data: data,
      kind: exprContext.resolveString(node['kind'] ?? node['chartType'], fallback: 'bar'),
      title: node['title'] != null ? exprContext.resolveString(node['title']) : null,
      height: exprContext.resolveDouble(node['height'], fallback: 170.0).clamp(110.0, 340.0),
      accent: GrassBagUiAdapter.resolveColor(node['color'], t),
    );
  }

  Widget _buildTimeline(BuildContext context, GbUiRenderBackend backend) {
    final t = GrassBagTokens.of(context);
    final raw = exprContext.resolve(node['items'] ?? node['entries']);
    final entries = <GbTimelineEntry>[];
    if (raw is List) {
      for (final item in raw) {
        if (item is Map) {
          entries.add(
            GbTimelineEntry(
              title: exprContext.resolveString(item['title']),
              subtitle: item['subtitle'] != null ? exprContext.resolveString(item['subtitle']) : null,
              timestamp: item['timestamp'] != null || item['time'] != null
                  ? exprContext.resolveString(item['timestamp'] ?? item['time'])
                  : null,
              color: GrassBagUiAdapter.resolveColor(item['color'], t),
              completed: exprContext.resolveBool(item['completed'] ?? item['done']),
            ),
          );
        }
      }
    }
    return backend.buildTimeline(context, entries: entries);
  }

  Widget _buildAvatar(BuildContext context, GbUiRenderBackend backend) {
    final t = GrassBagTokens.of(context);
    return backend.buildAvatar(
      context,
      label: exprContext.resolveString(node['label'] ?? node['name'], fallback: 'GB'),
      imageUrl: node['url'] != null || node['imageUrl'] != null
          ? exprContext.resolveString(node['url'] ?? node['imageUrl'])
          : null,
      size: exprContext.resolveDouble(node['size'], fallback: 40.0).clamp(24.0, 96.0),
      color: GrassBagUiAdapter.resolveColor(node['color'], t),
      online: exprContext.resolveBool(node['online']),
    );
  }

  Widget _buildShape(BuildContext context, GbUiRenderBackend backend) {
    final t = GrassBagTokens.of(context);
    return backend.buildShape(
      context,
      kind: exprContext.resolveString(node['shape'] ?? node['kind'], fallback: 'rounded_rectangle'),
      width: node['width'] != null ? exprContext.resolveDouble(node['width']) : null,
      height: node['height'] != null ? exprContext.resolveDouble(node['height']) : null,
      cornerRadius: exprContext.resolveDouble(node['cornerRadius'], fallback: 12.0),
      fillColor: GrassBagUiAdapter.resolveColor(node['fill'] ?? node['color'], t),
      strokeColor: GrassBagUiAdapter.resolveColor(node['stroke'], t),
      strokeWidth: exprContext.resolveDouble(node['strokeWidth'], fallback: 0.0),
      child: node['child'] is Map
          ? _childWidget(Map<String, dynamic>.from(node['child'] as Map))
          : null,
    );
  }

  Widget _buildImage(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final sysName = exprContext.resolveString(node['systemName'] ?? node['icon']);
    if (sysName.isNotEmpty) {
      final sz = exprContext.resolveDouble(node['size'] ?? node['width'], fallback: 22.0);
      final color = GrassBagUiAdapter.resolveColor(node['color'] ?? node['foregroundStyle'], t) ?? t.primary;
      return Icon(GrassBagUiAdapter.resolveIcon(sysName), size: sz, color: color);
    }
    final rawUrl = exprContext.resolveString(node['url'] ?? node['src']);
    final safeUrl = sduiSanitizeExternalUrl(rawUrl);
    final w = node['width'] != null ? exprContext.resolveDouble(node['width']) : null;
    final h = node['height'] != null ? exprContext.resolveDouble(node['height']) : 160.0;
    final radius = exprContext.resolveDouble(node['cornerRadius'], fallback: 14.0);
    if (safeUrl != null) {
      final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 2.0;
      final viewportW = MediaQuery.maybeSizeOf(context)?.width ?? 420.0;
      final targetLogicalW = (w != null && w.isFinite && w > 0) ? w : viewportW;
      final cacheW = (targetLogicalW * dpr).round().clamp(64, maxImageCacheDimensionPx);
      return ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: Image.network(
          safeUrl,
          width: w,
          height: h,
          cacheWidth: cacheW,
          fit: BoxFit.cover,
          errorBuilder: (_, __, ___) => Container(
            width: w,
            height: h,
            color: t.fill2,
            alignment: Alignment.center,
            child: Icon(CupertinoIcons.photo, color: t.text3),
          ),
        ),
      );
    }
    return const SizedBox.shrink();
  }

  Widget _buildIcon(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final name = exprContext.resolveString(node['name'] ?? node['systemName'] ?? node['icon']);
    final color = GrassBagUiAdapter.resolveColor(node['color'], t) ?? t.primary;
    final size = exprContext.resolveDouble(node['size'], fallback: 22.0);
    if (node['squircle'] == true) {
      return GrassBagSquircleIcon(
        icon: GrassBagUiAdapter.resolveIcon(name),
        color: color,
        size: size.clamp(28.0, 64.0),
        iconSize: (size * 0.48).clamp(13.0, 28.0),
        filled: node['filled'] == true,
      );
    }
    return Icon(GrassBagUiAdapter.resolveIcon(name), size: size, color: color);
  }

  Widget _buildLabel(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final title = exprContext.resolveString(node['title'] ?? node['text']);
    final iconName = exprContext.resolveString(node['systemImage'] ?? node['icon']);
    final color = GrassBagUiAdapter.resolveColor(node['color'] ?? node['foregroundStyle'], t) ?? t.text;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (iconName.isNotEmpty) ...[
          Icon(GrassBagUiAdapter.resolveIcon(iconName), size: 16, color: color),
          const SizedBox(width: 6),
        ],
        Flexible(
          child: Text(
            title,
            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: color),
          ),
        ),
      ],
    );
  }

  Widget _buildLink(BuildContext context, GbUiRenderBackend backend) {
    final label = exprContext.resolveString(node['title'] ?? node['label'] ?? node['url']);
    final url = exprContext.resolveString(node['url'] ?? node['destination']);
    return backend.buildButton(
      context,
      label: label,
      icon: CupertinoIcons.arrow_up_right_square,
      variant: GbButtonVariant.ghost,
      height: 36,
      tier: tier,
      onTap: url.isNotEmpty
          ? () => unawaited(
                _dispatchResolvedAction(
                  context,
                  GbUiAction(type: 'open_url', value: url),
                ),
              )
          : null,
    );
  }
}

class _GbCardSectionNode extends StatefulWidget {
  const _GbCardSectionNode({
    required this.node,
    required this.tier,
    required this.exprContext,
    required this.onAction,
    this.onStateChange,
    this.onCopied,
    required this.depth,
  });

  final Map<String, dynamic> node;
  final GrassBagGlassTier tier;
  final GbExpressionContext exprContext;
  final GbUiActionCallback onAction;
  final void Function(String key, Object? value)? onStateChange;
  final ValueChanged<String>? onCopied;
  final int depth;

  @override
  State<_GbCardSectionNode> createState() => _GbCardSectionNodeState();
}

class _GbCardSectionNodeState extends State<_GbCardSectionNode> {
  late bool _collapsed;

  @override
  void initState() {
    super.initState();
    _collapsed = widget.node['collapsed'] == true;
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final backend = GrassBagUiAdapter.of(context);
    final title = widget.exprContext.resolveString(widget.node['title']);
    final subtitle = widget.exprContext.resolveString(widget.node['subtitle']);
    final collapsible = widget.node['collapsible'] == true;
    final children = GbUiNodeRenderer._mapList(widget.node['children']);
    final gap = widget.exprContext.resolveDouble(widget.node['gap'] ?? widget.node['spacing'], fallback: 10.0).clamp(0.0, 48.0);
    final trailingSpec = widget.node['trailing'] is Map
        ? Map<String, dynamic>.from(widget.node['trailing'] as Map)
        : null;

    return backend.buildCard(
      context,
      borderRadius: 20,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (title.isNotEmpty || subtitle.isNotEmpty)
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: collapsible ? () => setState(() => _collapsed = !_collapsed) : null,
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (title.isNotEmpty)
                          Text(
                            title,
                            style: TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.2,
                              color: t.text,
                            ),
                          ),
                        if (subtitle.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(
                            subtitle,
                            style: TextStyle(fontSize: 12, color: t.text3),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (trailingSpec != null) ...[
                    const SizedBox(width: 8),
                    GbUiNodeRenderer(
                      node: trailingSpec,
                      tier: widget.tier,
                      exprContext: widget.exprContext,
                      onAction: widget.onAction,
                      onStateChange: widget.onStateChange,
                      onCopied: widget.onCopied,
                      depth: widget.depth + 1,
                    ),
                  ],
                  if (collapsible) ...[
                    const SizedBox(width: 6),
                    Icon(
                      _collapsed ? CupertinoIcons.chevron_down : CupertinoIcons.chevron_up,
                      size: 14,
                      color: t.text3,
                    ),
                  ],
                ],
              ),
            ),
          if (!_collapsed && children.isNotEmpty) ...[
            if (title.isNotEmpty || subtitle.isNotEmpty) const SizedBox(height: 12),
            for (var i = 0; i < children.length; i++) ...[
              if (i > 0) SizedBox(height: gap),
              GbUiNodeRenderer(
                node: children[i],
                tier: widget.tier,
                exprContext: widget.exprContext,
                onAction: widget.onAction,
                onStateChange: widget.onStateChange,
                onCopied: widget.onCopied,
                depth: widget.depth + 1,
              ),
            ],
          ],
        ],
      ),
    );
  }
}

class _GbTabsNode extends StatefulWidget {
  const _GbTabsNode({
    required this.node,
    required this.tier,
    required this.exprContext,
    required this.onAction,
    this.onStateChange,
    this.onCopied,
    required this.depth,
  });

  final Map<String, dynamic> node;
  final GrassBagGlassTier tier;
  final GbExpressionContext exprContext;
  final GbUiActionCallback onAction;
  final void Function(String key, Object? value)? onStateChange;
  final ValueChanged<String>? onCopied;
  final int depth;

  @override
  State<_GbTabsNode> createState() => _GbTabsNodeState();
}

class _GbTabsNodeState extends State<_GbTabsNode> {
  int _selected = 0;

  @override
  Widget build(BuildContext context) {
    final items = GbUiNodeRenderer._mapList(widget.node['items']);
    if (items.isEmpty) return const SizedBox.shrink();
    final safeIdx = _selected.clamp(0, items.length - 1);
    final backend = GrassBagUiAdapter.of(context);
    final labels = [
      for (final item in items)
        widget.exprContext.resolveString(item['label'], fallback: '标签'),
    ];
    final activeChild = items[safeIdx]['child'];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        backend.buildSegmentedControl(
          context,
          labels: labels,
          selectedIndex: safeIdx,
          tier: widget.tier,
          height: 36,
          onSelected: (i) => setState(() => _selected = i),
        ),
        if (activeChild is Map) ...[
          const SizedBox(height: 12),
          GbUiNodeRenderer(
            node: Map<String, dynamic>.from(activeChild),
            tier: widget.tier,
            exprContext: widget.exprContext,
            onAction: widget.onAction,
            onStateChange: widget.onStateChange,
            onCopied: widget.onCopied,
            depth: widget.depth + 1,
          ),
        ],
      ],
    );
  }
}

class _GbTextFieldNode extends StatefulWidget {
  const _GbTextFieldNode({
    required this.node,
    required this.exprContext,
    this.onStateChange,
    this.onSubmitAction,
  });

  final Map<String, dynamic> node;
  final GbExpressionContext exprContext;
  final void Function(String key, Object? value)? onStateChange;
  final Future<void> Function(GbUiAction action)? onSubmitAction;

  @override
  State<_GbTextFieldNode> createState() => _GbTextFieldNodeState();
}

class _GbTextFieldNodeState extends State<_GbTextFieldNode> {
  late final TextEditingController _ctrl;

  String get _bindKey => widget.node['bind']?.toString().trim() ?? '';

  String _resolveBoundText() {
    if (_bindKey.isEmpty) return widget.exprContext.resolveString(widget.node['value']);
    return widget.exprContext.state[_bindKey]?.toString() ?? '';
  }

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: _resolveBoundText());
  }

  @override
  void didUpdateWidget(covariant _GbTextFieldNode oldWidget) {
    super.didUpdateWidget(oldWidget);
    final external = _resolveBoundText();
    if (_ctrl.text != external) {
      _ctrl.value = TextEditingValue(
        text: external,
        selection: TextSelection.collapsed(offset: external.length),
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
    final backend = GrassBagUiAdapter.of(context);
    final label = widget.exprContext.resolveString(widget.node['label']);
    final placeholder = widget.exprContext.resolveString(widget.node['placeholder']);
    final maxLines = widget.exprContext.resolveInt(widget.node['maxLines'], fallback: 1).clamp(1, 10);
    final submitAct = GbUiAction.tryParse(widget.node['onSubmit']);
    return backend.buildTextField(
      context,
      controller: _ctrl,
      label: label.isNotEmpty ? label : null,
      placeholder: placeholder.isNotEmpty ? placeholder : null,
      maxLines: maxLines,
      obscureText: widget.node['obscure'] == true,
      onChanged: (val) {
        if (_bindKey.isNotEmpty) widget.onStateChange?.call(_bindKey, val);
      },
      onSubmitted: submitAct != null
          ? (_) => unawaited(widget.onSubmitAction?.call(submitAct))
          : null,
    );
  }
}
