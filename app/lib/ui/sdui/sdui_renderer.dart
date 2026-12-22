import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import '../../services/native_bridge.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../common/grassbag_sheets.dart';
import '../web/web_embed.dart';
import 'schemastery_form.dart';
import 'sdui_security.dart';

export 'sdui_security.dart'
    show
        SduiRenderBudget,
        kSduiMaxCodeDiffLines,
        kSduiMaxDepth,
        kSduiMaxMarkdownLines,
        kSduiMaxNodes,
        kSduiMaxTableColumns,
        kSduiMaxTableRows,
        sduiIsSafeExternalUrl,
        sduiSanitizeExternalUrl,
        sduiSanitizeNodeTree,
        sduiValidateAction;

typedef SduiActionCallback = FutureOr<String?> Function(String actionId, Map<String, dynamic>? payload);

/// Tier 2 SDUI v1 Declarative Native Renderer supporting all 14 atomic node types
/// from `docs/gbridge-v1-spec.md` §6 (`column`, `row`, `card`, `section`, `tabs`,
/// `text`, `markdown`, `code_diff`, `metric`, `kv_list`, `progress`, `badge`,
/// `table`, `chart`, `schema_form`, `actions`).
class SduiNodeRenderer extends StatelessWidget {
  const SduiNodeRenderer({
    super.key,
    required this.node,
    required this.tier,
    required this.onAction,
    this.onCopied,
    this.depth = 0,
  }) : _sanitized = false;

  const SduiNodeRenderer._sanitized({
    super.key,
    required this.node,
    required this.tier,
    required this.onAction,
    this.onCopied,
    required this.depth,
  }) : _sanitized = true;

  static const int maxDepth = kSduiMaxDepth;
  static const int maxNodes = kSduiMaxNodes;

  static final RegExp _markdownInlineRe =
      RegExp(r'(\*\*[^*]+\*\*|`[^`]+`|\[[^\]]+\]\([^)]+\))');

  /// Validates an external URL against the strict `http`/`https` allowlist.
  static String? sanitizeExternalUrl(String? raw) =>
      sduiSanitizeExternalUrl(raw);

  /// Returns `true` iff [raw] is a safe `http`/`https` external URL.
  static bool isSafeExternalUrl(String? raw) => sduiIsSafeExternalUrl(raw);

  /// Sanitizes an SDUI node tree once with bounded depth, node budget, and cycle detection.
  static Map<String, dynamic> sanitizeTree(
    Map<String, dynamic> root, {
    int maxDepth = kSduiMaxDepth,
    int maxNodes = kSduiMaxNodes,
  }) =>
      sduiSanitizeNodeTree(root, maxDepth: maxDepth, maxNodes: maxNodes);

  final Map<String, dynamic> node;
  final GrassBagGlassTier tier;
  final SduiActionCallback onAction;
  final ValueChanged<String>? onCopied;
  final int depth;
  final bool _sanitized;

  @override
  Widget build(BuildContext context) {
    final effectiveDepth = depth < 0 ? 0 : depth;
    if (effectiveDepth > maxDepth) {
      return _buildTruncationNotice(context, 'depth');
    }
    final safeNode = _sanitized
        ? node
        : sduiSanitizeNodeTree(
            node,
            initialDepth: effectiveDepth,
            maxDepth: maxDepth,
            maxNodes: maxNodes,
          );
    final type = safeNode['type']?.toString() ?? 'text';
    if (type == kSduiTruncatedNodeType) {
      return _buildTruncationNotice(context, safeNode['reason']?.toString());
    }
    return switch (type) {
      'column' => _buildColumn(context, safeNode, effectiveDepth),
      'row' => _buildRow(context, safeNode, effectiveDepth),
      'card' || 'section' => _SduiCardSection(
          node: safeNode,
          tier: tier,
          onAction: onAction,
          onCopied: onCopied,
          depth: effectiveDepth,
        ),
      'tabs' => _SduiTabsNode(
          node: safeNode,
          tier: tier,
          onAction: onAction,
          onCopied: onCopied,
          depth: effectiveDepth,
        ),
      'metric' => _buildMetric(context, safeNode),
      'kv_list' => _buildKvList(context, safeNode),
      'progress' => _buildProgress(context, safeNode),
      'badge' => _buildBadge(context, safeNode),
      'table' => _buildTable(context, safeNode),
      'chart' => _buildChart(context, safeNode),
      'code_diff' => _buildCodeDiff(context, safeNode),
      'schema_form' => _buildSchemaForm(context, safeNode),
      'actions' => _buildActions(context, safeNode),
      'button' => _buildSingleAction(context, safeNode),
      'alert' => _buildAlert(context, safeNode),
      'markdown' => _buildMarkdown(context, safeNode),
      'text' || _ => _buildText(context, safeNode),
    };
  }

  static Widget _buildTruncationNotice(BuildContext context, String? reason) {
    final t = GrassBagTokens.of(context);
    final message = switch (reason) {
      'depth' => '（嵌套层级超过上限，已省略渲染）',
      'cycle' => '（检测到循环引用，已省略渲染）',
      _ => '（节点数量超过上限，其余内容已省略）',
    };
    return Text(
      message,
      style: TextStyle(fontSize: 12, color: t.text3),
    );
  }

  static List<Map<String, dynamic>> _mapList(Object? raw) => sduiToMapList(raw);

  static Map<String, dynamic> _mapOrEmpty(Object? raw) =>
      sduiToStringKeyMap(raw);

  static double _parseFiniteDouble(Object? raw, {double fallback = 0.0}) =>
      sduiParseFiniteDouble(raw, fallback: fallback);

  static List<Map<String, dynamic>> _childrenOf(Map<String, dynamic> target) =>
      _mapList(target['children']);

  static bool _containsNestedLayoutContainer(Map<String, dynamic> cardNode) {
    final children = _childrenOf(cardNode);
    for (final child in children) {
      final childType = child['type']?.toString();
      if (childType == 'column' ||
          childType == 'row' ||
          childType == 'card' ||
          childType == 'section' ||
          childType == 'tabs' ||
          childType == 'table' ||
          childType == 'schema_form') {
        return true;
      }
    }
    return false;
  }

  Widget _buildColumn(
    BuildContext context,
    Map<String, dynamic> target,
    int effectiveDepth,
  ) {
    final gap = _parseFiniteDouble(target['gap'], fallback: 10.0)
        .clamp(0.0, 64.0)
        .toDouble();
    final items = _childrenOf(target);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < items.length; i++) ...[
          if (i > 0) SizedBox(height: gap),
          SduiNodeRenderer._sanitized(
            node: items[i],
            tier: tier,
            onAction: onAction,
            onCopied: onCopied,
            depth: effectiveDepth + 1,
          ),
        ],
      ],
    );
  }

  Widget _buildRow(
    BuildContext context,
    Map<String, dynamic> target,
    int effectiveDepth,
  ) {
    final gap = _parseFiniteDouble(target['gap'], fallback: 10.0)
        .clamp(0.0, 64.0)
        .toDouble();
    final items = _childrenOf(target);
    if (items.isEmpty) return const SizedBox.shrink();
    final equalHeightCards = effectiveDepth <= 2 &&
        items.length >= 2 &&
        items.every((c) {
          final type = c['type']?.toString();
          if (type == 'metric') return true;
          if (type == 'card' || type == 'section') {
            return !_containsNestedLayoutContainer(c);
          }
          return false;
        });
    if (items.length >= 3 && MediaQuery.sizeOf(context).width < 480) {
      // Paired rows (no LayoutBuilder, safe inside IntrinsicHeight!) with an odd trailing card
      // spanning full width so narrow screens never show ragged or orphan half-width cards.
      final rows = <Widget>[];
      for (var i = 0; i < items.length; i += 2) {
        if (i > 0) rows.add(SizedBox(height: gap));
        final hasSecond = i + 1 < items.length;
        if (!hasSecond) {
          rows.add(
            SduiNodeRenderer._sanitized(
              node: items[i],
              tier: tier,
              onAction: onAction,
              onCopied: onCopied,
              depth: effectiveDepth + 1,
            ),
          );
        } else {
          final pairRow = Row(
            crossAxisAlignment:
                equalHeightCards ? CrossAxisAlignment.stretch : CrossAxisAlignment.start,
            children: [
              Expanded(
                child: SduiNodeRenderer._sanitized(
                  node: items[i],
                  tier: tier,
                  onAction: onAction,
                  onCopied: onCopied,
                  depth: effectiveDepth + 1,
                ),
              ),
              SizedBox(width: gap),
              Expanded(
                child: SduiNodeRenderer._sanitized(
                  node: items[i + 1],
                  tier: tier,
                  onAction: onAction,
                  onCopied: onCopied,
                  depth: effectiveDepth + 1,
                ),
              ),
            ],
          );
          rows.add(equalHeightCards ? IntrinsicHeight(child: pairRow) : pairRow);
        }
      }
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: rows,
      );
    }
    final row = Row(
      crossAxisAlignment: equalHeightCards ? CrossAxisAlignment.stretch : CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < items.length; i++) ...[
          if (i > 0) SizedBox(width: gap),
          Expanded(
            child: SduiNodeRenderer._sanitized(
              node: items[i],
              tier: tier,
              onAction: onAction,
              onCopied: onCopied,
              depth: effectiveDepth + 1,
            ),
          ),
        ],
      ],
    );
    return equalHeightCards ? IntrinsicHeight(child: row) : row;
  }

  Color _toneColor(GrassBagTokens t, String? tone) => switch (tone) {
        'good' || 'ok' => t.ok,
        'warn' || 'warning' => t.warn,
        'bad' || 'danger' || 'error' => t.err,
        'accent' || 'info' => t.primary,
        'muted' => t.text3,
        _ => t.text,
      };

  Widget _buildMarkdown(BuildContext context, Map<String, dynamic> target) {
    final t = GrassBagTokens.of(context);
    final raw = target['value']?.toString() ?? '';
    final tone = _toneColor(t, target['tone']?.toString());
    final lines = raw.split('\n');
    final truncatedLines = target['_sduiTruncatedLines'] == true;

    List<InlineSpan> parseInline(String text, TextStyle base) {
      final spans = <InlineSpan>[];
      var cursor = 0;
      for (final m in _markdownInlineRe.allMatches(text)) {
        if (m.start > cursor) {
          spans.add(TextSpan(text: text.substring(cursor, m.start)));
        }
        final tok = m.group(0)!;
        if (tok.startsWith('**') && tok.endsWith('**') && tok.length > 4) {
          spans.add(
            TextSpan(
              text: tok.substring(2, tok.length - 2),
              style: base.copyWith(fontWeight: FontWeight.w700),
            ),
          );
        } else if (tok.startsWith('`') && tok.endsWith('`') && tok.length > 2) {
          spans.add(
            TextSpan(
              text: tok.substring(1, tok.length - 1),
              style: base.copyWith(
                fontFamily: 'monospace',
                fontSize: (base.fontSize ?? 14.0) - 1.0,
                backgroundColor: t.fill1,
              ),
            ),
          );
        } else if (tok.startsWith('[')) {
          final sep = tok.indexOf('](');
          final label = sep > 1 ? tok.substring(1, sep) : tok;
          final rawUrl = (sep > 1 && tok.endsWith(')'))
              ? tok.substring(sep + 2, tok.length - 1)
              : '';
          final safeUrl = sduiSanitizeExternalUrl(rawUrl);
          if (safeUrl != null) {
            spans.add(
              WidgetSpan(
                alignment: PlaceholderAlignment.baseline,
                baseline: TextBaseline.alphabetic,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () async {
                    var opened = openUrlInNewTab(safeUrl);
                    if (!opened && GrassBagNativeBridge.instance.hasNativeChannel) {
                      opened = await GrassBagNativeBridge.instance.openExternalUrl(safeUrl);
                    }
                    if (!opened) {
                      await Clipboard.setData(ClipboardData(text: safeUrl));
                      onCopied?.call('已复制链接：$safeUrl');
                    }
                  },
                  onLongPress: () {
                    Clipboard.setData(ClipboardData(text: safeUrl));
                    onCopied?.call('已复制链接：$safeUrl');
                  },
                  child: Text(
                    label,
                    style: base.copyWith(
                      color: t.primary,
                      fontWeight: FontWeight.w500,
                      decoration: TextDecoration.underline,
                      decorationColor: t.primary.withValues(alpha: 0.45),
                    ),
                  ),
                ),
              ),
            );
          } else {
            spans.add(
              TextSpan(
                text: label,
                style: base,
              ),
            );
          }
        } else {
          spans.add(TextSpan(text: tok));
        }
        cursor = m.end;
      }
      if (cursor < text.length) {
        spans.add(TextSpan(text: text.substring(cursor)));
      }
      return spans;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final rawLine in lines)
          if (rawLine.trim().isEmpty)
            const SizedBox(height: 6)
          else
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: () {
                final trimmed = rawLine.trim();
                if (trimmed.startsWith('### ')) {
                  return Text(
                    trimmed.substring(4).trim(),
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: tone),
                  );
                }
                if (trimmed.startsWith('## ')) {
                  return Text(
                    trimmed.substring(3).trim(),
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: tone),
                  );
                }
                if (trimmed.startsWith('# ')) {
                  return Text(
                    trimmed.substring(2).trim(),
                    style: TextStyle(fontSize: 16.5, fontWeight: FontWeight.w700, color: tone),
                  );
                }
                final isBullet = trimmed.startsWith('- ') || trimmed.startsWith('* ');
                final body = isBullet ? trimmed.substring(2).trim() : trimmed;
                final baseStyle = TextStyle(fontSize: 14, height: 1.48, color: tone);
                final rich = Text.rich(TextSpan(style: baseStyle, children: parseInline(body, baseStyle)));
                if (!isBullet) return rich;
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 7, right: 7),
                      child: Container(
                        width: 4.5,
                        height: 4.5,
                        decoration: BoxDecoration(color: t.primary, shape: BoxShape.circle),
                      ),
                    ),
                    Expanded(child: rich),
                  ],
                );
              }(),
            ),
        if (truncatedLines)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '（内容超过 $kSduiMaxMarkdownLines 行上限，其余行已省略）',
              style: TextStyle(fontSize: 11.5, color: t.text3),
            ),
          ),
      ],
    );
  }

  Widget _buildText(BuildContext context, Map<String, dynamic> target) {
    final t = GrassBagTokens.of(context);
    final val = target['value']?.toString() ?? '';
    final style = target['style']?.toString() ?? 'body';
    final tone = _toneColor(t, target['tone']?.toString());
    return Text(
      val,
      style: TextStyle(
        fontSize: switch (style) {
          'title' => 16,
          'caption' => 12,
          'mono' => 12.5,
          _ => 14,
        },
        fontWeight: style == 'title' ? FontWeight.w600 : FontWeight.w400,
        fontFamily: style == 'mono' ? 'monospace' : null,
        height: 1.48,
        color: tone,
      ),
    );
  }

  static GrassBagGlassTier _resolveTier(
    BuildContext context,
    GrassBagGlassTier requested,
  ) =>
      GrassBagGlassTierScope.maybeOf(context) != null
          ? resolveAmbientGlassTier(context)
          : resolveEffectiveGlassTier(context, requested);

  static ({Color color, double thickness}) _dividerStyle(
    BuildContext context,
    GrassBagGlassTier requested,
  ) {
    final t = GrassBagTokens.of(context);
    final ambientTier = _resolveTier(context, requested);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    if (highContrast) {
      return (color: t.sepStrong, thickness: 1.0);
    }
    if (isSolid) {
      return (color: t.sep, thickness: 0.65);
    }
    return (
      color: t.sep.withValues(alpha: t.sep.a * (isLiquid ? 0.64 : 0.84)),
      thickness: 0.5,
    );
  }

  Widget _buildMetric(BuildContext context, Map<String, dynamic> target) {
    final t = GrassBagTokens.of(context);
    final label = target['label']?.toString() ?? '';
    final value = target['value']?.toString() ?? '-';
    final delta = target['delta']?.toString();
    final color = _toneColor(t, target['tone']?.toString());
    return _SduiGlassCard(
      tier: tier,
      borderRadius: 18,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11.5, color: t.text3)),
          const SizedBox(height: 5),
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, letterSpacing: -0.3, color: color),
          ),
          if (delta != null && delta.isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(delta, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: color)),
          ],
        ],
      ),
    );
  }

  Widget _buildKvList(BuildContext context, Map<String, dynamic> target) {
    final t = GrassBagTokens.of(context);
    final divider = _dividerStyle(context, tier);
    final raw = _mapList(target['items']);
    final truncatedCount = target['_sduiTruncatedCount'] is int
        ? target['_sduiTruncatedCount'] as int
        : 0;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < raw.length; i++) ...[
          if (i > 0) Divider(height: 14, thickness: divider.thickness, color: divider.color),
          Row(
            children: [
              Expanded(
                flex: 4,
                child: Text(raw[i]['key']?.toString() ?? '', style: TextStyle(fontSize: 13, color: t.text3)),
              ),
              Expanded(
                flex: 6,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    Flexible(
                      child: Text(
                        raw[i]['value']?.toString() ?? '',
                        textAlign: TextAlign.right,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          fontFamily: raw[i]['copyable'] == true ? 'monospace' : null,
                          color: t.text,
                        ),
                      ),
                    ),
                    if (raw[i]['copyable'] == true) ...[
                      const SizedBox(width: 4),
                      Tooltip(
                        message: '复制',
                        child: GrassBagSpringTap(
                          onTap: () {
                            final val = raw[i]['value']?.toString() ?? '';
                            Clipboard.setData(ClipboardData(text: val));
                            onCopied?.call(val);
                          },
                          haptic: true,
                          borderRadius: 999,
                          pressedScale: 0.88,
                          child: SizedBox(
                            width: 34,
                            height: 34,
                            child: Center(
                              child: Icon(CupertinoIcons.doc_on_doc, size: 13.5, color: t.primary),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ],
        if (truncatedCount > 0) ...[
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              '（列表超过节点上限，已省略其余 $truncatedCount 项）',
              style: TextStyle(fontSize: 11.5, color: t.text3),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildProgress(BuildContext context, Map<String, dynamic> target) {
    final t = GrassBagTokens.of(context);
    final val = _parseFiniteDouble(target['value']);
    final maxVal = _parseFiniteDouble(target['max'], fallback: 100.0);
    final rawRatio = maxVal <= 0 ? 0.0 : val / maxVal;
    final ratio = rawRatio.isFinite ? rawRatio.clamp(0.0, 1.0).toDouble() : 0.0;
    final label = target['label']?.toString();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (label != null) ...[
          Text(label, style: TextStyle(fontSize: 12.5, color: t.text2)),
          const SizedBox(height: 8),
        ],
        GrassBagProgressBar(
          value: ratio,
          height: 6.5,
          trackColor: t.fill1,
          color: t.primary,
        ),
      ],
    );
  }

  Widget _buildBadge(BuildContext context, Map<String, dynamic> target) {
    final t = GrassBagTokens.of(context);
    final ambientTier = _resolveTier(context, tier);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final tone = _toneColor(t, target['tone']?.toString());
    final fill = tone.withValues(
      alpha: t.isDark
          ? (isSolid ? 0.28 : (isLiquid ? 0.16 : 0.22))
          : (isSolid ? 0.19 : (isLiquid ? 0.10 : 0.145)),
    );
    final side = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : (isSolid
            ? BorderSide(
                color: tone.withValues(alpha: t.isDark ? 0.34 : 0.24),
                width: 0.65,
              )
            : BorderSide.none);
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: ShapeDecoration(
          color: fill,
          shape: StadiumBorder(side: side),
        ),
        child: Text(
          target['label']?.toString() ?? '',
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: tone),
        ),
      ),
    );
  }

  Widget _buildTable(BuildContext context, Map<String, dynamic> target) {
    final t = GrassBagTokens.of(context);
    final divider = _dividerStyle(context, tier);
    final rawCols = target['columns'];
    final cols = rawCols is List
        ? rawCols.take(kSduiMaxTableColumns).map((e) => e?.toString() ?? '').toList()
        : const <String>[];
    final rawRows = target['rows'];
    final rows = rawRows is List
        ? rawRows
            .whereType<List<dynamic>>()
            .take(kSduiMaxTableRows)
            .map((r) => r.take(kSduiMaxTableColumns).map((c) => c?.toString() ?? '').toList())
            .toList()
        : const <List<String>>[];
    final truncatedRows = target['_sduiTruncatedRows'] is int
        ? target['_sduiTruncatedRows'] as int
        : (rawRows is List && rawRows.length > kSduiMaxTableRows
            ? rawRows.length - kSduiMaxTableRows
            : 0);
    final colCount = math.min(
      kSduiMaxTableColumns,
      cols.isNotEmpty
          ? cols.length
          : rows.fold<int>(0, (m, r) => math.max(m, r.length)),
    );
    if (colCount == 0) return const SizedBox.shrink();
    final tableBody = Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (cols.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Row(
              children: [
                for (var i = 0; i < colCount; i++)
                  Expanded(
                    flex: i == 0 ? 16 : 9,
                    child: Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Text(
                        i < cols.length ? cols[i] : '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.text3),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        for (final row in rows) ...[
          Divider(height: 1, thickness: divider.thickness, color: divider.color),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              children: [
                for (var i = 0; i < colCount; i++)
                  Expanded(
                    flex: i == 0 ? 16 : 9,
                    child: Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Text(
                        i < row.length ? row[i] : '',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: i == 0 ? FontWeight.w500 : FontWeight.w400,
                          color: i == 0 ? t.text : t.text2,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
        if (truncatedRows > 0)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                '（表格超过 $kSduiMaxTableRows 行上限，已省略其余 $truncatedRows 行）',
                style: TextStyle(fontSize: 11.5, color: t.text3),
              ),
            ),
          ),
      ],
    );
    if (colCount < 4) return tableBody;
    return LayoutBuilder(
      builder: (_, box) {
        final rawMinW = math.max(box.maxWidth.isFinite ? box.maxWidth : 320.0, colCount * 110.0);
        final minW = rawMinW.clamp(200.0, 4096.0).toDouble();
        return ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (bounds) => const LinearGradient(
            begin: Alignment.centerLeft,
            end: Alignment.centerRight,
            colors: [Colors.white, Colors.white, Colors.transparent],
            stops: [0.0, 0.93, 1.0],
          ).createShader(bounds),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            padding: const EdgeInsets.only(right: 16),
            child: SizedBox(width: minW, child: tableBody),
          ),
        );
      },
    );
  }

  Widget _buildChart(BuildContext context, Map<String, dynamic> target) {
    final t = GrassBagTokens.of(context);
    final chartType = target['chartType']?.toString() ?? 'bar';
    final rawSeries = _mapList(target['series']);
    final parsedSeries = <({String name, List<Map<String, dynamic>> points})>[
      for (final s in rawSeries)
        if (_mapList(s['points']).isNotEmpty)
          (name: s['name']?.toString() ?? '', points: _mapList(s['points'])),
    ];
    if (parsedSeries.isEmpty) return const SizedBox.shrink();
    final palette = <Color>[t.primary, t.ok, t.warn, t.dusk];

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (parsedSeries.length > 1) ...[
          Wrap(
            spacing: 12,
            runSpacing: 4,
            children: [
              for (var i = 0; i < parsedSeries.length; i++)
                if (parsedSeries[i].name.isNotEmpty)
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: palette[i % palette.length],
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 5),
                      Text(parsedSeries[i].name, style: TextStyle(fontSize: 11, color: t.text2)),
                    ],
                  ),
            ],
          ),
          const SizedBox(height: 6),
        ],
        SizedBox(
          height: 148,
          child: CustomPaint(
            painter: _SduiChartPainter(
              chartType: chartType,
              seriesList: [for (final s in parsedSeries) s.points],
              palette: palette,
              labelColor: t.text3,
              gridColor: _dividerStyle(context, tier).color,
              gridStrokeWidth: _dividerStyle(context, tier).thickness,
              fontFamily: DefaultTextStyle.of(context).style.fontFamily,
              fontFamilyFallback: DefaultTextStyle.of(context).style.fontFamilyFallback,
            ),
            child: const SizedBox.expand(),
          ),
        ),
      ],
    );
  }

  Widget _buildAlert(BuildContext context, Map<String, dynamic> target) {
    final toneName = target['tone']?.toString() ?? 'warn';
    final title = target['title']?.toString() ?? '';
    final message = target['message']?.toString() ?? target['value']?.toString() ?? '';
    final bannerTone = switch (toneName) {
      'good' || 'ok' => GrassBagBannerTone.ok,
      'bad' || 'danger' || 'error' => GrassBagBannerTone.error,
      'accent' || 'info' => GrassBagBannerTone.info,
      _ => GrassBagBannerTone.warn,
    };
    final icon = switch (toneName) {
      'good' || 'ok' => CupertinoIcons.checkmark_circle_fill,
      'bad' || 'danger' || 'error' => CupertinoIcons.exclamationmark_triangle_fill,
      'accent' || 'info' => CupertinoIcons.info_circle_fill,
      _ => CupertinoIcons.exclamationmark_circle_fill,
    };
    return GrassBagStatusBanner(
      tone: bannerTone,
      icon: icon,
      title: title.isNotEmpty && message.isNotEmpty ? title : null,
      message: message.isNotEmpty ? message : title,
      borderRadius: 16,
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
    );
  }

  Widget _buildCodeDiff(BuildContext context, Map<String, dynamic> target) {
    final t = GrassBagTokens.of(context);
    final ambientTier = _resolveTier(context, tier);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final isNested = _SduiCardScope.isInside(context);
    final path = target['path']?.toString() ?? 'diff';
    final diff = target['diff']?.toString() ?? '';
    final lines = diff.split('\n');
    final truncatedLines = target['_sduiTruncatedLines'] == true;
    var maxCols = 40;
    for (final l in lines) {
      var cols = 0;
      for (final cu in l.codeUnits) {
        cols += cu > 0xFF ? 2 : 1;
      }
      if (cols > maxCols) maxCols = cols;
    }
    final contentWidth = (maxCols * 7.4 + 28.0).clamp(280.0, 2600.0);
    final diffBorder = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : (isSolid
            ? BorderSide(color: t.sep, width: 0.65)
            : BorderSide.none);
    final copyPillFill = t.isDark
        ? Colors.white.withValues(alpha: isSolid ? 0.14 : (isLiquid ? 0.08 : 0.11))
        : const Color(0xFF0E1E32)
            .withValues(alpha: isSolid ? 0.10 : (isLiquid ? 0.055 : 0.08));
    final copyPillSide = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : (isSolid
            ? BorderSide(color: t.sep, width: 0.65)
            : BorderSide.none);

    final diffCard = ClipRSuperellipse(
      borderRadius: BorderRadius.circular(16),
      child: Container(
        decoration: ShapeDecoration(
          color: t.codeBg,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(16),
            side: diffBorder,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
              color: t.codeBar,
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      path,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: t.codeFg),
                    ),
                  ),
                  Tooltip(
                    message: '复制 Diff',
                    child: GrassBagSpringTap(
                      enablePointerGlow: false,
                      haptic: true,
                      onTap: () {
                        Clipboard.setData(ClipboardData(text: diff));
                        onCopied?.call('已复制 Diff · $path');
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 3.5),
                        decoration: ShapeDecoration(
                          color: copyPillFill,
                          shape: StadiumBorder(side: copyPillSide),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(CupertinoIcons.doc_on_doc, size: 11, color: t.codeFg),
                            const SizedBox(width: 4),
                            Text(
                              '复制',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: t.codeFg,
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
            Padding(
              padding: const EdgeInsets.all(10),
              child: ShaderMask(
                blendMode: BlendMode.dstIn,
                shaderCallback: (bounds) => const LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  colors: [Colors.white, Colors.white, Colors.transparent],
                  stops: [0.0, 0.94, 1.0],
                ).createShader(bounds),
                child: SelectionArea(
                  contextMenuBuilder: buildGrassBagSelectableContextMenu,
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    physics: const BouncingScrollPhysics(),
                    padding: const EdgeInsets.only(right: 16),
                    child: SizedBox(
                      width: contentWidth,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final line in lines)
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                              color: line.startsWith('+') && !line.startsWith('+++')
                                  ? t.ok.withValues(alpha: t.isDark ? 0.16 : 0.13)
                                  : (line.startsWith('-') && !line.startsWith('---')
                                      ? t.err.withValues(alpha: t.isDark ? 0.16 : 0.12)
                                      : null),
                              child: Text(
                                line,
                                softWrap: false,
                                overflow: TextOverflow.visible,
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 11.5,
                                  color: line.startsWith('+') && !line.startsWith('+++')
                                      ? (t.isDark ? const Color(0xFF6EE7B7) : const Color(0xFF0D7A4F))
                                      : (line.startsWith('-') && !line.startsWith('---')
                                          ? (t.isDark ? const Color(0xFFFCA5A5) : const Color(0xFFC42B2B))
                                          : (line.startsWith('@@')
                                              ? (t.isDark ? const Color(0xFF93C5FD) : const Color(0xFF2563EB))
                                              : t.codeFg)),
                                ),
                              ),
                            ),
                          if (truncatedLines)
                            Padding(
                              padding: const EdgeInsets.only(top: 6, left: 6),
                              child: Text(
                                '（Diff 超过 $kSduiMaxCodeDiffLines 行上限，其余行已省略）',
                                style: TextStyle(fontSize: 11, color: t.text3),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
    return RepaintBoundary(
      child: (isSolid || highContrast || isNested)
          ? diffCard
          : CustomPaint(
              foregroundPainter: GrassBagFresnelRimPainter(
                isDark: t.isDark,
                borderRadius: 16,
                innerWell: true,
                frosted: ambientTier == GrassBagGlassTier.frosted,
                paintTopSheen: false,
                strokeWidth: isLiquid ? 0.68 : 0.58,
              ),
              child: diffCard,
            ),
    );
  }

  Widget _buildSchemaForm(BuildContext context, Map<String, dynamic> target) {
    final schema = _mapOrEmpty(target['schema']);
    final values = _mapOrEmpty(target['values']);
    final submitId = target['submitActionId']?.toString() ?? 'submit';
    return SchemasteryForm(
      schema: schema,
      initialValues: values,
      tier: _resolveTier(context, tier),
      insideGlass: true,
      onSubmit: (v) async {
        final violation = sduiValidateAction(actionId: submitId);
        if (violation != null) return violation;
        return await onAction(submitId, v);
      },
    );
  }

  Widget _buildActions(BuildContext context, Map<String, dynamic> target) {
    final t = GrassBagTokens.of(context);
    final items = _mapList(target['items']);
    final truncatedCount = target['_sduiTruncatedCount'] is int
        ? target['_sduiTruncatedCount'] as int
        : 0;
    final wrap = Wrap(
      spacing: 8,
      runSpacing: 8,
      children: [
        for (var i = 0; i < items.length; i++)
          _buildSingleAction(context, items[i], slotKey: '$i'),
      ],
    );
    if (truncatedCount <= 0) return wrap;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        wrap,
        const SizedBox(height: 6),
        Text(
          '（操作项超过节点上限，已省略其余 $truncatedCount 项）',
          style: TextStyle(fontSize: 11.5, color: t.text3),
        ),
      ],
    );
  }

  Widget _buildSingleAction(
    BuildContext context,
    Map<String, dynamic> item, {
    String slotKey = 'single',
  }) {
    final id = (item['id'] ?? item['actionId'])?.toString() ?? 'action';
    final label = item['label']?.toString() ?? id;
    final style = (item['style'] ?? item['variant'])?.toString() ?? 'secondary';
    final confirmText = item['confirmText']?.toString().trim();
    final payload = item['payload'] is Map
        ? sduiToStringKeyMap(item['payload'])
        : null;
    return _SduiActionButton(
      key: ValueKey('sdui-action:$slotKey:$id:$style'),
      actionId: id,
      label: label,
      style: style,
      confirmText: confirmText,
      itemMeta: item,
      payload: payload,
      tier: _resolveTier(context, tier),
      onAction: onAction,
    );
  }
}

class _SduiActionButton extends StatefulWidget {
  const _SduiActionButton({
    super.key,
    required this.actionId,
    required this.label,
    required this.style,
    required this.confirmText,
    required this.itemMeta,
    required this.payload,
    required this.tier,
    required this.onAction,
  });

  final String actionId;
  final String label;
  final String style;
  final String? confirmText;
  final Map<String, dynamic> itemMeta;
  final Map<String, dynamic>? payload;
  final GrassBagGlassTier tier;
  final SduiActionCallback onAction;

  @override
  State<_SduiActionButton> createState() => _SduiActionButtonState();
}

class _SduiActionButtonState extends State<_SduiActionButton> {
  bool _busy = false;
  bool _confirming = false;
  String? _error;
  int _actionSeq = 0;

  @override
  void didUpdateWidget(covariant _SduiActionButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.actionId != widget.actionId ||
        oldWidget.confirmText != widget.confirmText ||
        oldWidget.label != widget.label ||
        oldWidget.style != widget.style) {
      _actionSeq++;
      _busy = false;
      _confirming = false;
      _error = null;
    }
  }

  Future<void> _trigger() async {
    if (_busy || _confirming) return;
    // Snapshot action identity and payload up front so a panel refresh during
    // the confirmation dialog can never swap in an unconfirmed action.
    final actionId = widget.actionId;
    final label = widget.label;
    final style = widget.style;
    final confirm = widget.confirmText;
    final itemMeta = sduiToStringKeyMap(widget.itemMeta);
    final payload = widget.payload != null
        ? sduiSafeDeepCopy(widget.payload, maxDepth: 12, maxNodes: 256)
            as Map<String, dynamic>
        : null;
    final seq = ++_actionSeq;

    final violation = sduiValidateAction(
      actionId: actionId,
      item: itemMeta,
      payload: payload,
    );
    if (violation != null) {
      if (mounted && seq == _actionSeq) {
        setState(() => _error = violation);
      }
      return;
    }

    if (confirm != null && confirm.isNotEmpty) {
      setState(() {
        _confirming = true;
        _error = null;
      });
      var ok = false;
      try {
        ok = await showGrassBagConfirmDialog(
          context,
          title: label,
          message: confirm,
          confirmLabel: '确认执行',
          isDestructive: style == 'danger',
        );
      } finally {
        if (mounted && seq == _actionSeq) {
          _confirming = false;
        }
      }
      if (!ok || !mounted || seq != _actionSeq || widget.actionId != actionId) {
        if (mounted && seq == _actionSeq) {
          setState(() {});
        }
        return;
      }
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    String? err;
    try {
      err = await widget.onAction(actionId, payload);
    } catch (e) {
      err = e.toString();
    } finally {
      if (mounted && seq == _actionSeq && widget.actionId == actionId) {
        setState(() {
          _busy = false;
          _error = err;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final locked = _busy || _confirming;
    final btn = widget.style == 'primary'
        ? GrassBagPrimaryGlassButton(
            label: _busy ? '执行中…' : widget.label,
            height: 40,
            tier: widget.tier,
            insideGlass: true,
            enabled: !locked,
            onTap: locked ? null : _trigger,
          )
        : GrassBagSecondaryGlassButton(
            label: _busy ? '执行中…' : widget.label,
            height: 40,
            tier: widget.tier,
            insideGlass: true,
            destructive: widget.style == 'danger',
            enabled: !locked,
            onTap: locked ? null : _trigger,
          );
    if (_error == null) return btn;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        btn,
        Padding(
          padding: const EdgeInsets.only(top: 4, left: 4),
          child: Text(_error!, style: TextStyle(fontSize: 11.5, color: t.err)),
        ),
      ],
    );
  }
}

class _SduiCardScope extends InheritedWidget {
  const _SduiCardScope({required super.child});

  static bool isInside(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_SduiCardScope>() != null;

  @override
  bool updateShouldNotify(covariant _SduiCardScope oldWidget) => false;
}

/// Three-tier Apple iOS 27 SDUI container card (`liquid` / `frosted` / `solid`).
/// Top-level cards render luminous borderless glass with a subtle Fresnel rim
/// (zero hard 0.5px borders or dirty shadows); nested cards/metrics degrade to
/// quiet borderless tonal recessed wells (zero box-in-box nesting). `solid` and
/// `highContrast` restore crisp structural outlines.
class _SduiGlassCard extends StatelessWidget {
  const _SduiGlassCard({
    required this.tier,
    required this.child,
    this.borderRadius = 22.0,
    this.padding,
  });

  final GrassBagGlassTier tier;
  final Widget child;
  final double borderRadius;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = SduiNodeRenderer._resolveTier(context, tier);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final isNested = _SduiCardScope.isInside(context);

    final Color fill;
    if (isNested) {
      fill = t.isDark
          ? Colors.white.withValues(alpha: isSolid ? 0.11 : (isLiquid ? 0.055 : 0.08))
          : const Color(0xFF0E1E32)
              .withValues(alpha: isSolid ? 0.075 : (isLiquid ? 0.035 : 0.055));
    } else if (isSolid) {
      fill = t.cardSolid;
    } else {
      fill = t.isDark
          ? Color.lerp(t.cardSolid, Colors.white, isLiquid ? 0.055 : 0.04)!
              .withValues(alpha: isLiquid ? 0.52 : 0.72)
          : Colors.white.withValues(alpha: isLiquid ? 0.68 : 0.84);
    }

    final side = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : (isSolid
            ? BorderSide(color: t.sep, width: 0.65)
            : BorderSide.none);

    final body = InheritedGlassSurfaceStyle(
      surfaceStyle: GlassSurfaceStyle.solid,
      child: _SduiCardScope(
        child: padding != null ? Padding(padding: padding!, child: child) : child,
      ),
    );

    final decorated = DecoratedBox(
      decoration: ShapeDecoration(
        color: fill,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(borderRadius),
          side: side,
        ),
      ),
      child: body,
    );

    final useFresnelRim = !isSolid && !highContrast && !isNested;
    return CustomPaint(
      foregroundPainter: useFresnelRim
          ? GrassBagFresnelRimPainter(
              isDark: t.isDark,
              borderRadius: borderRadius,
              frosted: !isLiquid,
              paintTopSheen: false,
              strokeWidth: isLiquid ? 0.68 : 0.58,
            )
          : null,
      child: decorated,
    );
  }
}

class _SduiCardSection extends StatefulWidget {
  const _SduiCardSection({
    required this.node,
    required this.tier,
    required this.onAction,
    this.onCopied,
    required this.depth,
  });

  final Map<String, dynamic> node;
  final GrassBagGlassTier tier;
  final SduiActionCallback onAction;
  final ValueChanged<String>? onCopied;
  final int depth;

  @override
  State<_SduiCardSection> createState() => _SduiCardSectionState();
}

class _SduiCardSectionState extends State<_SduiCardSection> {
  late bool _collapsed;

  @override
  void initState() {
    super.initState();
    _collapsed = widget.node['collapsed'] == true;
  }

  @override
  void didUpdateWidget(covariant _SduiCardSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldCollapsed = oldWidget.node['collapsed'] == true;
    final newCollapsed = widget.node['collapsed'] == true;
    if (oldCollapsed != newCollapsed) {
      _collapsed = newCollapsed;
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final title = widget.node['title']?.toString();
    final subtitle = widget.node['subtitle']?.toString();
    final collapsible = widget.node['collapsible'] == true;
    final children = SduiNodeRenderer._mapList(widget.node['children']);

    return _SduiGlassCard(
      tier: widget.tier,
      borderRadius: 22,
      padding: const EdgeInsets.all(15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (title != null)
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: collapsible
                  ? () {
                      HapticFeedback.selectionClick();
                      setState(() => _collapsed = !_collapsed);
                    }
                  : null,
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: collapsible ? 34 : 0),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            title,
                            style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: t.text),
                          ),
                          if (subtitle != null)
                            Text(subtitle, style: TextStyle(fontSize: 12, color: t.text3)),
                        ],
                      ),
                    ),
                    if (collapsible)
                      AnimatedRotation(
                        turns: _collapsed ? 0.0 : 0.5,
                        duration: GrassBagMotion.duration(
                          context,
                          GrassBagMotion.disclosureDuration,
                        ),
                        curve: Curves.easeOutCubic,
                        child: Icon(
                          CupertinoIcons.chevron_down,
                          size: 14,
                          color: t.text3,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          GrassBagSmoothDisclosure(
            expanded: !_collapsed && children.isNotEmpty,
            child: (!_collapsed && children.isNotEmpty)
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (title != null) const SizedBox(height: 12),
                      for (var i = 0; i < children.length; i++) ...[
                        if (i > 0) const SizedBox(height: 10),
                        SduiNodeRenderer._sanitized(
                          node: children[i],
                          tier: widget.tier,
                          onAction: widget.onAction,
                          onCopied: widget.onCopied,
                          depth: widget.depth + 1,
                        ),
                      ],
                    ],
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }
}

class _SduiTabsNode extends StatefulWidget {
  const _SduiTabsNode({
    required this.node,
    required this.tier,
    required this.onAction,
    this.onCopied,
    required this.depth,
  });

  final Map<String, dynamic> node;
  final GrassBagGlassTier tier;
  final SduiActionCallback onAction;
  final ValueChanged<String>? onCopied;
  final int depth;

  @override
  State<_SduiTabsNode> createState() => _SduiTabsNodeState();
}

class _SduiTabsNodeState extends State<_SduiTabsNode> {
  int _idx = 0;
  int _prevIdx = 0;

  @override
  void didUpdateWidget(covariant _SduiTabsNode oldWidget) {
    super.didUpdateWidget(oldWidget);
    final items = SduiNodeRenderer._mapList(widget.node['items']);
    if (items.isEmpty) {
      _idx = 0;
      _prevIdx = 0;
    } else {
      final maxIdx = items.length - 1;
      if (_idx > maxIdx) _idx = maxIdx;
      if (_prevIdx > maxIdx) _prevIdx = maxIdx;
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = SduiNodeRenderer._mapList(widget.node['items']);
    if (items.isEmpty) return const SizedBox.shrink();
    final safeIdx = _idx.clamp(0, items.length - 1);
    final rawChild = items[safeIdx]['child'];
    final child = rawChild is Map ? sduiToStringKeyMap(rawChild) : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        GrassBagSegmentedControl(
          labels: [for (final it in items) it['label']?.toString() ?? ''],
          selectedIndex: safeIdx,
          tier: SduiNodeRenderer._resolveTier(context, widget.tier),
          onSelected: (i) => setState(() {
            _prevIdx = _idx;
            _idx = i;
          }),
        ),
        const SizedBox(height: 12),
        if (child != null)
          GrassBagDirectionalTabSwitcher(
            direction: safeIdx >= _prevIdx ? 1 : -1,
            duration: const Duration(milliseconds: 175),
            child: SduiNodeRenderer._sanitized(
              key: ValueKey('sdui-tab-$safeIdx'),
              node: child,
              tier: widget.tier,
              onAction: widget.onAction,
              onCopied: widget.onCopied,
              depth: widget.depth + 1,
            ),
          ),
      ],
    );
  }
}

class _SduiChartPainter extends CustomPainter {
  const _SduiChartPainter({
    required this.chartType,
    required this.seriesList,
    required this.palette,
    required this.labelColor,
    required this.gridColor,
    this.gridStrokeWidth = 0.5,
    this.fontFamily,
    this.fontFamilyFallback,
  });

  final String chartType;
  final List<List<Map<String, dynamic>>> seriesList;
  final List<Color> palette;
  final Color labelColor;
  final Color gridColor;
  final double gridStrokeWidth;
  final String? fontFamily;
  final List<String>? fontFamilyFallback;

  @override
  void paint(Canvas canvas, Size size) {
    if (palette.isEmpty || seriesList.isEmpty || size.width <= 0 || size.height <= 0) return;
    final count = seriesList.fold<int>(0, (m, pts) => math.max(m, pts.length));
    if (count == 0) return;
    var maxY = 1.0;
    for (final pts in seriesList) {
      for (final p in pts) {
        final v = SduiNodeRenderer._parseFiniteDouble(p['y']);
        if (v.isFinite && v > maxY) maxY = v;
      }
    }
    if (!maxY.isFinite || maxY <= 0) maxY = 1.0;
    const plotTop = 8.0;
    final plotBottom = math.max(plotTop + 1.0, size.height - 22.0);
    final plotH = math.max(1.0, plotBottom - plotTop);

    // Subtle baseline grid + compact Y-axis reference labels (max & mid) for scale readability
    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = gridStrokeWidth;
    canvas.drawLine(Offset(0, plotBottom), Offset(size.width, plotBottom), gridPaint);
    canvas.drawLine(Offset(0, plotTop + plotH * 0.5), Offset(size.width, plotTop + plotH * 0.5), gridPaint);
    String fmtTick(double v) {
      if (!v.isFinite) return '0';
      if (v >= 1000000) return '${(v / 1000000).toStringAsFixed(1)}M';
      if (v >= 1000) return '${(v / 1000).toStringAsFixed(1)}k';
      return v == v.roundToDouble() ? v.toInt().toString() : v.toStringAsFixed(1);
    }
    for (final (tickVal, tickY) in [(maxY, plotTop), (maxY * 0.5, plotTop + plotH * 0.5)]) {
      final tp = TextPainter(
        text: TextSpan(
          text: fmtTick(tickVal),
          style: TextStyle(
            fontSize: 9.5,
            fontFamily: fontFamily,
            fontFamilyFallback: fontFamilyFallback,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: labelColor.withValues(alpha: 0.78),
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(2, tickY - tp.height * 0.5));
    }

    final slotW = size.width / count;
    if (!slotW.isFinite || slotW <= 0) return;

    if (chartType == 'line') {
      for (var sIdx = 0; sIdx < seriesList.length; sIdx++) {
        final pts = seriesList[sIdx];
        final color = palette[sIdx % palette.length];
        final path = Path();
        final linePaint = Paint()
          ..color = color
          ..strokeWidth = 2.4
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round;
        var hasStarted = false;
        for (var i = 0; i < pts.length; i++) {
          final y = math.max(0.0, SduiNodeRenderer._parseFiniteDouble(pts[i]['y']));
          final cx = slotW * (i + 0.5);
          final cy = plotBottom - (y / maxY) * plotH;
          if (!cx.isFinite || !cy.isFinite) continue;
          if (!hasStarted) {
            path.moveTo(cx, cy);
            hasStarted = true;
          } else {
            path.lineTo(cx, cy);
          }
          canvas.drawCircle(Offset(cx, cy), pts.length > 24 ? 2.2 : 3.2, Paint()..color = color);
        }
        if (hasStarted) {
          canvas.drawPath(path, linePaint);
        }
      }
    } else {
      final sCount = seriesList.length;
      final groupW = math.min(slotW * 0.72, sCount * 28.0);
      final singleBarW = (groupW / sCount).clamp(2.5, math.max(2.5, math.min(28.0, slotW * 0.62)));
      for (var sIdx = 0; sIdx < sCount; sIdx++) {
        final pts = seriesList[sIdx];
        final color = palette[sIdx % palette.length];
        for (var i = 0; i < pts.length; i++) {
          final y = math.max(0.0, SduiNodeRenderer._parseFiniteDouble(pts[i]['y']));
          if (y <= 0) continue;
          final h = math.max(2.0, (y / maxY) * plotH);
          final groupLeft = slotW * (i + 0.5) - (singleBarW * sCount) / 2;
          final left = groupLeft + sIdx * singleBarW;
          if (!h.isFinite || !left.isFinite) continue;
          final radius = Radius.circular(math.min(6.0, singleBarW / 2));
          final rrect = RRect.fromRectAndCorners(
            Rect.fromLTWH(left, plotBottom - h, math.max(1.5, singleBarW - (sCount > 1 ? 1.5 : 0.0)), h),
            topLeft: radius,
            topRight: radius,
          );
          canvas.drawRRect(
            rrect,
            Paint()
              ..shader = LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [color, color.withValues(alpha: 0.55)],
              ).createShader(rrect.outerRect),
          );
        }
      }
    }

    // X-axis labels (automatically thinned on dense series + collision-checked so
    // rightmost adjacent ticks never collide)
    final primaryPoints = seriesList.first;
    if (primaryPoints.isEmpty) return;
    final maxLabels = math.max(2, (size.width / 46.0).floor());
    final labelStep = math.max(1, (count / maxLabels).ceil());
    final lastIdx = primaryPoints.length - 1;
    var lastPaintedRight = double.negativeInfinity;
    for (var i = 0; i < primaryPoints.length; i++) {
      if (i != 0 && i != lastIdx && i % labelStep != 0) continue;
      final lbl = primaryPoints[i]['x']?.toString() ?? '';
      if (lbl.isEmpty) continue;
      final tp = TextPainter(
        text: TextSpan(
          text: lbl,
          style: TextStyle(
            fontSize: 10.5,
            fontFamily: fontFamily,
            fontFamilyFallback: fontFamilyFallback,
            color: labelColor,
          ),
        ),
        textDirection: TextDirection.ltr,
        maxLines: 1,
        ellipsis: '…',
      )..layout(maxWidth: math.max(18.0, slotW * labelStep - 4.0));
      final dx = (slotW * (i + 0.5) - tp.width / 2)
          .clamp(0.0, math.max(0.0, size.width - tp.width))
          .toDouble();
      if (dx < lastPaintedRight + 4.0) continue;
      tp.paint(canvas, Offset(dx, plotBottom + 5));
      lastPaintedRight = dx + tp.width;
    }
  }

  @override
  bool shouldRepaint(covariant _SduiChartPainter old) =>
      old.chartType != chartType ||
      old.seriesList != seriesList ||
      old.palette != palette ||
      old.labelColor != labelColor ||
      old.gridColor != gridColor ||
      old.gridStrokeWidth != gridStrokeWidth ||
      old.fontFamily != fontFamily ||
      old.fontFamilyFallback != fontFamilyFallback;
}
