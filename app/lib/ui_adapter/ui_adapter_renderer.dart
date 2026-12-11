import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import '../theme/grassbag_glass.dart';
import '../theme/grassbag_theme.dart';
import '../ui/common/grassbag_sheets.dart';
import '../ui/sdui/sdui_renderer.dart';
import 'flutter_impeller_backend.dart';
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
      'column' => _buildColumn(context),
      'row' => _buildRow(context),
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
      'tabs' => _GbTabsNode(
          node: node,
          tier: tier,
          exprContext: exprContext,
          onAction: onAction,
          onStateChange: onStateChange,
          onCopied: onCopied,
          depth: depth,
        ),
      'list_tile' => _buildListTile(context, backend),
      'metric' => backend.buildMetric(
          context,
          label: exprContext.resolveString(node['label']),
          value: exprContext.resolveString(node['value'], fallback: '-'),
          delta: (node['delta'] ?? node['hint']) != null
              ? exprContext.resolveString(node['delta'] ?? node['hint'])
              : null,
          tone: _parseTone(exprContext.resolveString(node['tone'])),
        ),
      'badge' => backend.buildBadge(
          context,
          label: exprContext.resolveString(node['label'] ?? node['value']),
          tone: _parseTone(exprContext.resolveString(node['tone'])),
        ),
      'progress' => backend.buildProgress(
          context,
          ratio: () {
            final v = exprContext.resolveDouble(node['value']);
            final m = exprContext.resolveDouble(node['max'], fallback: 100.0);
            return m <= 0 ? 0.0 : (v / m).clamp(0.0, 1.0);
          }(),
          label: node['label'] != null ? exprContext.resolveString(node['label']) : null,
          tone: _parseTone(exprContext.resolveString(node['tone'])),
        ),
      'alert' => backend.buildAlert(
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
      'switch' => _buildSwitch(context, backend),
      'slider' => _buildSlider(context, backend),
      'segmented' => _buildSegmented(context, backend),
      'text_field' => _GbTextFieldNode(
          node: node,
          exprContext: exprContext,
          onStateChange: onStateChange,
          onSubmitAction: (act) => _dispatchResolvedAction(context, act),
        ),
      'chips' => _buildChips(context, backend),
      'button' => _buildButton(context, backend, node),
      'actions' => _buildActions(context, backend),
      'text' => _buildText(context),
      'markdown' || 'code_diff' || 'kv_list' || 'table' || 'chart' || 'schema_form' =>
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

  Future<void> _dispatchResolvedAction(BuildContext context, GbUiAction raw) async {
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
    if (resolvedAction.confirmMessage != null && resolvedAction.confirmMessage!.isNotEmpty) {
      final ok = await showGrassBagConfirmDialog(
        context,
        title: resolvedAction.confirmTitle ?? '确认操作',
        message: resolvedAction.confirmMessage!,
        confirmLabel: '确认',
        isDestructive: resolvedAction.destructive,
      );
      if (!ok || !context.mounted) return;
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
    final tplMap = Map<String, dynamic>.from(template);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < rawItems.length; i++) ...[
          if (i > 0) SizedBox(height: gap),
          _childWidget(tplMap, ctxOverride: exprContext.withLoop(item: rawItems[i], index: i)),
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
