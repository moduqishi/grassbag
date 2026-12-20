import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityData;

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';

/// Display mode for the Subagents workspace.
enum SubagentViewMode {
  topology,
  list,
}

/// Normalized lifecycle status buckets used by telemetry pills and tree nodes.
enum SubagentNodeStatusKind {
  running,
  waiting,
  completed,
  failed,
  interrupted,
}

/// Classifies a raw subagent status string into a canonical lifecycle bucket.
SubagentNodeStatusKind classifySubagentStatus(String rawStatus) {
  final st = rawStatus.trim().toLowerCase();
  if (st == 'running' || st == 'active' || st == 'streaming' || st == 'in_progress') {
    return SubagentNodeStatusKind.running;
  }
  if (st == 'pending' || st == 'queued' || st == 'waiting' || st == 'scheduled') {
    return SubagentNodeStatusKind.waiting;
  }
  if (st == 'failed' || st == 'error') {
    return SubagentNodeStatusKind.failed;
  }
  if (st == 'interrupted' || st == 'cancelled' || st == 'canceled' || st == 'aborted') {
    return SubagentNodeStatusKind.interrupted;
  }
  return SubagentNodeStatusKind.completed;
}

/// Aggregated live status counters displayed in [SubagentTelemetryBar].
@immutable
class SubagentTelemetrySummary {
  const SubagentTelemetrySummary({
    required this.running,
    required this.waiting,
    required this.completed,
    required this.attention,
  });

  factory SubagentTelemetrySummary.fromItems(List<SubagentItem> items) {
    var running = 0;
    var waiting = 0;
    var completed = 0;
    var attention = 0;
    for (final item in items) {
      switch (classifySubagentStatus(item.status)) {
        case SubagentNodeStatusKind.running:
          running += 1;
        case SubagentNodeStatusKind.waiting:
          waiting += 1;
        case SubagentNodeStatusKind.completed:
          completed += 1;
        case SubagentNodeStatusKind.failed:
        case SubagentNodeStatusKind.interrupted:
          attention += 1;
      }
    }
    return SubagentTelemetrySummary(
      running: running,
      waiting: waiting,
      completed: completed,
      attention: attention,
    );
  }

  final int running;
  final int waiting;
  final int completed;
  final int attention;

  int get total => running + waiting + completed + attention;
}

/// Flattened, render-ready node in a cycle-safe, depth-bounded subagent forest.
@immutable
class SubagentTopologyNode {
  const SubagentTopologyNode({
    required this.item,
    required this.parentId,
    required this.depth,
    required this.logicalDepth,
    required this.childCount,
    required this.isLastSibling,
    required this.ancestorHasNextSibling,
    this.isOrphan = false,
    this.brokeCycle = false,
  });

  final SubagentItem item;
  final String? parentId;

  /// Effective visual depth clamped to `[0, maxDepth]`.
  final int depth;

  /// True unclamped depth before applying [maxDepth] protection.
  final int logicalDepth;

  final int childCount;
  final bool isLastSibling;

  /// For each ancestor column `0 .. depth - 1`, whether that ancestor still has
  /// following siblings so vertical continuation guide lines should continue.
  final List<bool> ancestorHasNextSibling;

  /// True when the item referenced an unknown/missing parent and was safely
  /// promoted to root level.
  final bool isOrphan;

  /// True when a cyclic parent chain was broken at this node.
  final bool brokeCycle;

  bool get wasDepthClamped => logicalDepth > depth;
}

/// Complete cycle-safe topology build result.
@immutable
class SubagentTopologyForest {
  const SubagentTopologyForest({
    required this.nodes,
    required this.rootCount,
    required this.maxLogicalDepth,
    required this.cyclesBroken,
    required this.orphansPromoted,
  });

  final List<SubagentTopologyNode> nodes;
  final int rootCount;
  final int maxLogicalDepth;
  final int cyclesBroken;
  final int orphansPromoted;
}

final RegExp _kAnsiEscapeRe = RegExp(r'\x1B\[[0-?]*[ -/]*[@-~]');
final RegExp _kControlCharsRe = RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]');

/// Extracts at most [maxLines] recent non-empty tail lines from [rawOutput],
/// scanning only the final [maxInputChars] characters to avoid O(N) UI stalls
/// on long streaming transcripts.
List<String> extractSubagentTailLines(
  String rawOutput, {
  int maxLines = 3,
  int maxCharsPerLine = 120,
  int maxInputChars = 4096,
}) {
  if (rawOutput.isEmpty || maxLines <= 0) return const [];
  final bounded = rawOutput.length > maxInputChars
      ? rawOutput.substring(rawOutput.length - maxInputChars)
      : rawOutput;
  final cleaned = bounded
      .replaceAll(_kAnsiEscapeRe, '')
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n');
  final rawLines = cleaned.split('\n');
  final collected = <String>[];
  for (var i = rawLines.length - 1; i >= 0 && collected.length < maxLines; i--) {
    final normalized = rawLines[i]
        .replaceAll(_kControlCharsRe, '')
        .replaceAll('\t', '  ')
        .trim();
    if (normalized.isEmpty) continue;
    if (normalized.length > maxCharsPerLine) {
      collected.add('${normalized.substring(0, math.max(1, maxCharsPerLine - 1))}…');
    } else {
      collected.add(normalized);
    }
  }
  return collected.reversed.toList(growable: false);
}

/// Builds a deterministic, cycle-safe, depth-bounded parent→child forest from
/// [items].
///
/// Parent resolution precedence for each subagent:
/// 1. Explicit [parentIdBySubagentId] override;
/// 2. [sessionBranches] lineage map (`node.parentSessionId`);
/// 3. Strict hierarchical ID prefix (`<parentId>/<suffix>` or `<parentId>:<suffix>`)
///    when `<parentId>` matches another subagent in [items].
///
/// Safety guarantees:
/// - Self-loops and multi-node cycles are broken deterministically without
///   dropping any node or recursing infinitely;
/// - Unknown/dangling parent IDs (or references to [rootSessionId]) are
///   gracefully placed at root level (`depth == 0`);
/// - Visual depth is capped at [maxDepth] so narrow 390pt screens never crush.
SubagentTopologyForest buildSubagentTopologyForest(
  List<SubagentItem> items, {
  Map<String, String?> parentIdBySubagentId = const {},
  Map<String, SessionBranchNode> sessionBranches = const {},
  String? rootSessionId,
  int maxDepth = 4,
}) {
  if (items.isEmpty) {
    return const SubagentTopologyForest(
      nodes: [],
      rootCount: 0,
      maxLogicalDepth: 0,
      cyclesBroken: 0,
      orphansPromoted: 0,
    );
  }

  final effectiveMaxDepth = math.max(0, maxDepth);
  final cleanRootSid = rootSessionId?.trim();

  // Deduplicate by id while preserving original order (blank ids get stable keys).
  final orderedKeys = <String>[];
  final itemByKey = <String, SubagentItem>{};
  final rawIdToKey = <String, String>{};
  for (var i = 0; i < items.length; i++) {
    final item = items[i];
    final trimmedId = item.id.trim();
    final key = trimmedId.isNotEmpty && !itemByKey.containsKey(trimmedId)
        ? trimmedId
        : '__anon_subagent_$i';
    orderedKeys.add(key);
    itemByKey[key] = item;
    if (trimmedId.isNotEmpty && !rawIdToKey.containsKey(trimmedId)) {
      rawIdToKey[trimmedId] = key;
    }
  }

  String? inferHierarchicalParent(String id) {
    String? bestMatch;
    for (final candidate in rawIdToKey.keys) {
      if (candidate == id || candidate.length >= id.length) continue;
      if (id.startsWith('$candidate/') || id.startsWith('$candidate:')) {
        if (bestMatch == null || candidate.length > bestMatch.length) {
          bestMatch = candidate;
        }
      }
    }
    return bestMatch;
  }

  // Step 1: resolve candidate parent for each node.
  final resolvedParent = <String, String?>{};
  final orphanKeys = <String>{};
  for (final key in orderedKeys) {
    final item = itemByKey[key]!;
    final id = item.id.trim();

    String? rawParent;
    if (id.isNotEmpty && parentIdBySubagentId.containsKey(id)) {
      rawParent = parentIdBySubagentId[id]?.trim();
    } else if (id.isNotEmpty && sessionBranches.containsKey(id)) {
      rawParent = sessionBranches[id]?.parentSessionId?.trim();
    } else if (id.isNotEmpty) {
      rawParent = inferHierarchicalParent(id);
    }

    if (rawParent == null || rawParent.isEmpty) {
      resolvedParent[key] = null;
      continue;
    }
    if (cleanRootSid != null && cleanRootSid.isNotEmpty && rawParent == cleanRootSid) {
      resolvedParent[key] = null;
      continue;
    }
    final parentKey = rawIdToKey[rawParent];
    if (parentKey == null) {
      // Missing parent -> gracefully promote to root level as orphan.
      resolvedParent[key] = null;
      orphanKeys.add(key);
    } else {
      resolvedParent[key] = parentKey;
    }
  }

  // Step 2: detect & break all self-loops and multi-node cycles deterministically.
  final cycleBrokenKeys = <String>{};
  // 0 = unvisited, 1 = visiting, 2 = verified acyclic
  final color = <String, int>{};
  for (final startKey in orderedKeys) {
    if ((color[startKey] ?? 0) == 2) continue;
    final path = <String>[];
    final pathIndex = <String, int>{};
    String? cur = startKey;
    while (cur != null && (color[cur] ?? 0) == 0) {
      color[cur] = 1;
      pathIndex[cur] = path.length;
      path.add(cur);
      final next = resolvedParent[cur];
      if (next == null) break;
      if ((color[next] ?? 0) == 1) {
        // Found a cycle along path[pathIndex[next] .. end].
        // Break the edge on the earliest-in-input-order node in the cycle so
        // that node becomes the deterministic cycle root.
        final cycleStart = pathIndex[next]!;
        String breakKey = path[cycleStart];
        var bestOrder = orderedKeys.indexOf(breakKey);
        for (var i = cycleStart + 1; i < path.length; i++) {
          final candidate = path[i];
          final ord = orderedKeys.indexOf(candidate);
          if (ord < bestOrder) {
            bestOrder = ord;
            breakKey = candidate;
          }
        }
        resolvedParent[breakKey] = null;
        cycleBrokenKeys.add(breakKey);
        break;
      }
      cur = next;
    }
    for (final nodeKey in path) {
      color[nodeKey] = 2;
    }
  }

  // Step 3: assemble adjacency lists preserving original sibling order.
  final roots = <String>[];
  final childrenByKey = <String, List<String>>{};
  for (final key in orderedKeys) {
    final parentKey = resolvedParent[key];
    if (parentKey == null) {
      roots.add(key);
    } else {
      childrenByKey.putIfAbsent(parentKey, () => <String>[]).add(key);
    }
  }

  // Step 4: iterative DFS flattening (no recursion stack risk even for 1000+ chain).
  final flattened = <SubagentTopologyNode>[];
  var maxLogicalDepth = 0;

  final stack = <({
    String key,
    String? parentId,
    int logicalDepth,
    bool isLastSibling,
    List<bool> ancestorHasNextSibling,
  })>[];

  for (var i = roots.length - 1; i >= 0; i--) {
    stack.add((
      key: roots[i],
      parentId: null,
      logicalDepth: 0,
      isLastSibling: i == roots.length - 1,
      ancestorHasNextSibling: const <bool>[],
    ));
  }

  while (stack.isNotEmpty) {
    final frame = stack.removeLast();
    final item = itemByKey[frame.key]!;
    final kids = childrenByKey[frame.key] ?? const <String>[];
    if (frame.logicalDepth > maxLogicalDepth) {
      maxLogicalDepth = frame.logicalDepth;
    }
    final visualDepth = math.min(frame.logicalDepth, effectiveMaxDepth);
    final trimmedAncestors = frame.ancestorHasNextSibling.length > visualDepth
        ? frame.ancestorHasNextSibling.sublist(0, visualDepth)
        : frame.ancestorHasNextSibling;

    flattened.add(
      SubagentTopologyNode(
        item: item,
        parentId: frame.parentId,
        depth: visualDepth,
        logicalDepth: frame.logicalDepth,
        childCount: kids.length,
        isLastSibling: frame.isLastSibling,
        ancestorHasNextSibling: List<bool>.unmodifiable(trimmedAncestors),
        isOrphan: orphanKeys.contains(frame.key),
        brokeCycle: cycleBrokenKeys.contains(frame.key),
      ),
    );

    if (kids.isNotEmpty) {
      final nextAncestors = frame.logicalDepth < effectiveMaxDepth
          ? <bool>[...trimmedAncestors, !frame.isLastSibling]
          : trimmedAncestors;
      for (var i = kids.length - 1; i >= 0; i--) {
        stack.add((
          key: kids[i],
          parentId: item.id,
          logicalDepth: frame.logicalDepth + 1,
          isLastSibling: i == kids.length - 1,
          ancestorHasNextSibling: nextAncestors,
        ));
      }
    }
  }

  return SubagentTopologyForest(
    nodes: List<SubagentTopologyNode>.unmodifiable(flattened),
    rootCount: roots.length,
    maxLogicalDepth: maxLogicalDepth,
    cyclesBroken: cycleBrokenKeys.length,
    orphansPromoted: orphanKeys.length,
  );
}

/// Top translucent Liquid Glass telemetry summary bar with refined semantic
/// status dots and a compact 「拓扑 / 列表」 segmented toggle.
class SubagentTelemetryBar extends StatelessWidget {
  const SubagentTelemetryBar({
    super.key,
    required this.summary,
    required this.mode,
    required this.onModeChanged,
    required this.supportsStreams,
    required this.kernelDisplayName,
  });

  final SubagentTelemetrySummary summary;
  final SubagentViewMode mode;
  final ValueChanged<SubagentViewMode> onModeChanged;
  final bool supportsStreams;
  final String kernelDisplayName;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final highContrast = MediaQuery.highContrastOf(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid ||
        reduceTransparency ||
        highContrast;
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    final pulseRunning = supportsStreams && summary.running > 0 && !reduceMotion;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagFresnelGlassSurface(
          key: const ValueKey('subagent-telemetry-bar'),
          borderRadius: 18,
          elevated: false,
          paintTopSheen: false,
          tintColor: isSolid ? t.cardSolid : null,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final metrics = Wrap(
                spacing: 12,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _TelemetryMetricDot(
                    key: const ValueKey('subagent-telemetry-running'),
                    color: t.primary,
                    label: '运行中',
                    count: summary.running,
                    pulsing: pulseRunning,
                    emphasize: summary.running > 0,
                  ),
                  _TelemetryMetricDot(
                    key: const ValueKey('subagent-telemetry-waiting'),
                    color: t.warn,
                    label: '等待',
                    count: summary.waiting,
                    pulsing: false,
                    emphasize: summary.waiting > 0,
                  ),
                  _TelemetryMetricDot(
                    key: const ValueKey('subagent-telemetry-completed'),
                    color: t.ok,
                    label: '已完成',
                    count: summary.completed,
                    pulsing: false,
                    emphasize: summary.completed > 0,
                  ),
                  if (summary.attention > 0)
                    _TelemetryMetricDot(
                      key: const ValueKey('subagent-telemetry-attention'),
                      color: t.err,
                      label: '异常',
                      count: summary.attention,
                      pulsing: false,
                      emphasize: true,
                    ),
                ],
              );

              final modeSwitch = _CompactViewModeToggle(
                mode: mode,
                onChanged: onModeChanged,
              );

              if (constraints.maxWidth >= 300) {
                return Row(
                  children: [
                    Expanded(child: metrics),
                    const SizedBox(width: 8),
                    modeSwitch,
                  ],
                );
              }

              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  metrics,
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: modeSwitch,
                  ),
                ],
              );
            },
          ),
        ),
        if (!supportsStreams) ...[
          const SizedBox(height: 8),
          _DegradedCapabilityNotice(
            key: const ValueKey('subagent-degraded-notice'),
            kernelDisplayName: kernelDisplayName,
          ),
        ],
      ],
    );
  }
}

class _TelemetryMetricDot extends StatelessWidget {
  const _TelemetryMetricDot({
    super.key,
    required this.color,
    required this.label,
    required this.count,
    required this.pulsing,
    required this.emphasize,
  });

  final Color color;
  final String label;
  final int count;
  final bool pulsing;
  final bool emphasize;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final labelColor = emphasize ? t.text2 : t.text3;
    final countColor = emphasize ? t.text : t.text3;
    final dotColor = emphasize ? color : color.withValues(alpha: t.isDark ? 0.55 : 0.45);

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        GrassBagStatusDot(
          color: dotColor,
          size: 6.0,
          pulsing: pulsing,
        ),
        const SizedBox(width: 5),
        Text(
          label,
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w500,
            letterSpacing: -0.1,
            color: labelColor,
          ),
        ),
        const SizedBox(width: 3.5),
        Text(
          '$count',
          style: TextStyle(
            fontSize: 12.0,
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: countColor,
          ),
        ),
      ],
    );
  }
}

class _CompactViewModeToggle extends StatelessWidget {
  const _CompactViewModeToggle({
    required this.mode,
    required this.onChanged,
  });

  final SubagentViewMode mode;
  final ValueChanged<SubagentViewMode> onChanged;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final highContrast = MediaQuery.highContrastOf(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid ||
        reduceTransparency ||
        highContrast;
    final isFrosted = !isSolid && ambientTier == GrassBagGlassTier.frosted;

    final trackColor = t.isDark
        ? (isSolid
            ? Color.lerp(t.cardSolid, Colors.white, 0.09)!
            : Colors.white.withValues(alpha: isFrosted ? 0.085 : 0.075))
        : (isSolid
            ? Color.lerp(t.cardSolid, Colors.black, 0.075)!
            : Colors.black.withValues(alpha: isFrosted ? 0.06 : 0.05));
    final activeColor = t.isDark
        ? (isSolid
            ? Color.lerp(t.cardSolid, Colors.white, 0.16)!
            : Colors.white.withValues(alpha: isFrosted ? 0.16 : 0.175))
        : (isSolid ? t.cardSolid : Colors.white.withValues(alpha: 0.96));
    final List<BoxShadow> activeShadows =
        (!isSolid && !reduceTransparency && !highContrast && !t.isDark)
            ? [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.06),
                  blurRadius: 4,
                  offset: const Offset(0, 1),
                ),
              ]
            : const [];

    Widget buildOption({
      required Key key,
      required SubagentViewMode value,
      required String label,
    }) {
      final selected = mode == value;
      return Semantics(
        button: true,
        selected: selected,
        label: '$label视图',
        child: GrassBagSpringTap(
          key: key,
          onTap: () {
            if (!selected) onChanged(value);
          },
          pressedScale: 0.96,
          enablePointerGlow: false,
          haptic: true,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
            decoration: ShapeDecoration(
              color: selected ? activeColor : Colors.transparent,
              shape: StadiumBorder(
                side: (selected && highContrast)
                    ? BorderSide(color: t.sepStrong, width: 1.0)
                    : BorderSide.none,
              ),
              shadows: selected ? activeShadows : const [],
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 11.5,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                letterSpacing: -0.1,
                color: selected ? t.text : t.text3,
              ),
            ),
          ),
        ),
      );
    }

    return DecoratedBox(
      decoration: ShapeDecoration(
        color: trackColor,
        shadows: const [],
        shape: StadiumBorder(
          side: highContrast
              ? BorderSide(color: t.sepStrong, width: 1.0)
              : BorderSide.none,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(2.5),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            buildOption(
              key: const ValueKey('subagents-view-mode-topology'),
              value: SubagentViewMode.topology,
              label: '拓扑',
            ),
            buildOption(
              key: const ValueKey('subagents-view-mode-list'),
              value: SubagentViewMode.list,
              label: '列表',
            ),
          ],
        ),
      ),
    );
  }
}

class _DegradedCapabilityNotice extends StatelessWidget {
  const _DegradedCapabilityNotice({
    super.key,
    required this.kernelDisplayName,
  });

  final String kernelDisplayName;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final highContrast = MediaQuery.highContrastOf(context);
    final isSolid =
        ambientTier == GrassBagGlassTier.solid || reduceTransparency;
    final cleanName = kernelDisplayName.trim().isNotEmpty ? kernelDisplayName.trim() : '当前';

    final content = Row(
      children: [
        Icon(
          CupertinoIcons.info_circle,
          size: 13.5,
          color: t.text3,
        ),
        const SizedBox(width: 7),
        Expanded(
          child: Text(
            '$cleanName 内核未启用子代理实时流能力，当前以静态只读层级展示。',
            style: TextStyle(
              fontSize: 11.5,
              height: 1.35,
              color: t.text2,
            ),
          ),
        ),
      ],
    );

    if (isSolid || highContrast) {
      final solidBg = t.isDark
          ? Color.lerp(t.cardSolid, Colors.white, 0.07)!
          : Color.lerp(t.cardSolid, Colors.black, 0.045)!;
      return DecoratedBox(
        decoration: ShapeDecoration(
          color: solidBg,
          shadows: const [],
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(14),
            side: highContrast
                ? BorderSide(color: t.sepStrong, width: 1.0)
                : BorderSide.none,
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: content,
        ),
      );
    }

    return GrassBagFresnelGlassSurface(
      borderRadius: 14,
      innerWell: true,
      elevated: false,
      paintTopSheen: false,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: content,
    );
  }
}

/// Interactive parent→child Subagent Topology Tree with capability-gated
/// in-place 3-line monospaced live tail previews and restrained Apple iOS 27
/// translucent Liquid Glass styling.
class SubagentTopologyTree extends StatefulWidget {
  const SubagentTopologyTree({
    super.key,
    required this.items,
    required this.supportsStreams,
    this.parentIdBySubagentId = const {},
    this.sessionBranches = const {},
    this.rootSessionId,
    this.rootAgentTitle,
    this.rootAgentModel,
    this.showRootAnchor = true,
    this.maxDepth = 4,
    this.initialExpandedIds,
    this.isConnected = true,
    this.onPrompt,
    this.onInterrupt,
    this.onInspect,
  });

  final List<SubagentItem> items;

  /// Capability gate from `AgentKernelPort.capabilities.subagentStreams`.
  final bool supportsStreams;

  /// Optional explicit childId -> parentId lineage map.
  final Map<String, String?> parentIdBySubagentId;

  /// Session branch metadata from app state used to infer parent→child edges.
  final Map<String, SessionBranchNode> sessionBranches;

  /// Active main session id treated as the root anchor (never an orphan parent).
  final String? rootSessionId;

  /// Optional label shown on the root main-agent anchor card.
  final String? rootAgentTitle;

  /// Optional model label shown on the root main-agent anchor card.
  final String? rootAgentModel;

  /// Whether to render the compact Main Agent root anchor above top-level subagents.
  final bool showRootAnchor;

  /// Maximum visual indent depth before clamping deeper branches.
  final int maxDepth;

  /// Optional initial expanded tail-window subagent IDs.
  /// When null and [supportsStreams] is true, up to 2 currently running subagents
  /// with non-empty output expand automatically on first mount.
  final Set<String>? initialExpandedIds;

  /// Whether host actions (prompt / interrupt) are currently executable.
  final bool isConnected;

  final void Function(SubagentItem item)? onPrompt;
  final Future<void> Function(SubagentItem item)? onInterrupt;
  final void Function(SubagentItem item)? onInspect;

  @override
  State<SubagentTopologyTree> createState() => _SubagentTopologyTreeState();
}

class _SubagentTopologyTreeState extends State<SubagentTopologyTree> {
  final Set<String> _expandedTailIds = <String>{};
  final Set<String> _userToggledIds = <String>{};

  @override
  void initState() {
    super.initState();
    _seedInitialExpanded();
  }

  @override
  void didUpdateWidget(covariant SubagentTopologyTree oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.supportsStreams && _expandedTailIds.isNotEmpty) {
      _expandedTailIds.clear();
    } else if (!oldWidget.supportsStreams && widget.supportsStreams) {
      _seedInitialExpanded();
    } else if (widget.supportsStreams && widget.initialExpandedIds == null) {
      for (final item in widget.items) {
        if (_expandedTailIds.length >= 2) break;
        if (_userToggledIds.contains(item.id) || _expandedTailIds.contains(item.id)) {
          continue;
        }
        if (classifySubagentStatus(item.status) == SubagentNodeStatusKind.running &&
            extractSubagentTailLines(item.outputPreview).isNotEmpty) {
          _expandedTailIds.add(item.id);
        }
      }
    }
  }

  void _seedInitialExpanded() {
    _expandedTailIds.clear();
    if (!widget.supportsStreams) return;
    if (widget.initialExpandedIds != null) {
      _expandedTailIds.addAll(widget.initialExpandedIds!);
      return;
    }
    var autoOpened = 0;
    for (final item in widget.items) {
      if (autoOpened >= 2) break;
      final kind = classifySubagentStatus(item.status);
      if (kind == SubagentNodeStatusKind.running &&
          extractSubagentTailLines(item.outputPreview).isNotEmpty) {
        _expandedTailIds.add(item.id);
        autoOpened += 1;
      }
    }
  }

  void _toggleTail(String id) {
    if (!widget.supportsStreams) return;
    setState(() {
      _userToggledIds.add(id);
      if (!_expandedTailIds.remove(id)) {
        _expandedTailIds.add(id);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final forest = buildSubagentTopologyForest(
      widget.items,
      parentIdBySubagentId: widget.parentIdBySubagentId,
      sessionBranches: widget.sessionBranches,
      rootSessionId: widget.rootSessionId,
      maxDepth: widget.maxDepth,
    );
    if (forest.nodes.isEmpty) return const SizedBox.shrink();

    final summary = SubagentTelemetrySummary.fromItems(widget.items);

    return LayoutBuilder(
      builder: (context, constraints) {
        final isCompact = constraints.maxWidth < 460;
        final indentStep = isCompact ? 16.0 : 22.0;
        final maxIndent = isCompact ? 64.0 : 110.0;

        return Column(
          key: const ValueKey('subagent-topology-tree'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.showRootAnchor)
              _MainAgentRootAnchor(
                title: widget.rootAgentTitle,
                model: widget.rootAgentModel,
                totalCount: forest.nodes.length,
                runningCount: summary.running,
                supportsStreams: widget.supportsStreams,
              ),
            for (var i = 0; i < forest.nodes.length; i++)
              _buildNodeRow(
                context: context,
                node: forest.nodes[i],
                indentStep: indentStep,
                maxIndent: maxIndent,
                hasRootTrunk: widget.showRootAnchor,
                topGap: (i == 0 && widget.showRootAnchor) ? 8.0 : 0.0,
                bottomGap: i < forest.nodes.length - 1 ? 8.0 : 0.0,
              ),
          ],
        );
      },
    );
  }

  Widget _buildNodeRow({
    required BuildContext context,
    required SubagentTopologyNode node,
    required double indentStep,
    required double maxIndent,
    required bool hasRootTrunk,
    required double topGap,
    required double bottomGap,
  }) {
    final item = node.item;
    final statusKind = classifySubagentStatus(item.status);
    final isRunning = statusKind == SubagentNodeStatusKind.running;
    final isWaiting = statusKind == SubagentNodeStatusKind.waiting;
    final canPrompt = widget.supportsStreams &&
        widget.onPrompt != null &&
        (isRunning || isWaiting);
    final canInterrupt = widget.supportsStreams &&
        widget.isConnected &&
        widget.onInterrupt != null &&
        isRunning;
    final canInspect = widget.onInspect != null && item.id.trim().isNotEmpty;

    final effectiveDepth = hasRootTrunk ? node.depth + 1 : node.depth;
    final gutterWidth = math.min(effectiveDepth * indentStep, maxIndent);

    final hasTail = widget.supportsStreams &&
        extractSubagentTailLines(item.outputPreview).isNotEmpty;
    final isTailExpanded = hasTail && _expandedTailIds.contains(item.id);

    // Build continuation flags matching visual columns `0 .. effectiveDepth - 1`.
    final ancestorColumns = hasRootTrunk
        ? <bool>[...node.ancestorHasNextSibling]
        : node.ancestorHasNextSibling;

    return RepaintBoundary(
      key: ValueKey('subagent-tree-node-${item.id}'),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (gutterWidth > 0)
              SizedBox(
                width: gutterWidth,
                child: CustomPaint(
                  painter: _TopologyBranchPainter(
                    tokens: GrassBagTokens.of(context),
                    glassTier: resolveAmbientGlassTier(context),
                    reduceTransparency:
                        GlassAccessibilityData.of(context).reduceTransparency,
                    highContrast: MediaQuery.highContrastOf(context),
                    depth: effectiveDepth,
                    indentStep: indentStep,
                    topGap: topGap,
                    isLastSibling: node.isLastSibling,
                    ancestorHasNextSibling: ancestorColumns,
                    accentActive: widget.supportsStreams && isRunning,
                    nodeStatusKind: statusKind,
                  ),
                ),
              ),
            Expanded(
              child: Padding(
                padding: EdgeInsets.only(top: topGap, bottom: bottomGap),
                child: _SubagentTopologyCard(
                  node: node,
                  statusKind: statusKind,
                  supportsStreams: widget.supportsStreams,
                  tailExpanded: isTailExpanded,
                  hasTail: hasTail,
                  onToggleTail: hasTail ? () => _toggleTail(item.id) : null,
                  onPrompt: canPrompt ? () => widget.onPrompt!(item) : null,
                  onInterrupt:
                      canInterrupt ? () => unawaited(widget.onInterrupt!(item)) : null,
                  onInspect: canInspect ? () => widget.onInspect!(item) : null,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MainAgentRootAnchor extends StatelessWidget {
  const _MainAgentRootAnchor({
    required this.title,
    required this.model,
    required this.totalCount,
    required this.runningCount,
    required this.supportsStreams,
  });

  final String? title;
  final String? model;
  final int totalCount;
  final int runningCount;
  final bool supportsStreams;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final highContrast = MediaQuery.highContrastOf(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid ||
        reduceTransparency ||
        highContrast;
    final isFrosted = !isSolid && ambientTier == GrassBagGlassTier.frosted;
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    final effectiveTitle =
        (title != null && title!.trim().isNotEmpty) ? title!.trim() : '主代理会话';
    final effectiveModel = (model != null && model!.trim().isNotEmpty) ? model!.trim() : null;
    final badgeBg = t.primary.withValues(
      alpha: t.isDark
          ? (isSolid ? 0.20 : (isFrosted ? 0.17 : 0.16))
          : (isSolid ? 0.13 : (isFrosted ? 0.11 : 0.10)),
    );

    return GrassBagFresnelGlassSurface(
      key: const ValueKey('subagent-root-anchor'),
      borderRadius: 16,
      elevated: false,
      paintTopSheen: false,
      tintColor: isSolid ? t.cardSolid : null,
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
      child: Row(
        children: [
          DecoratedBox(
            decoration: ShapeDecoration(
              color: badgeBg,
              shape: RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(10),
              ),
            ),
            child: SizedBox(
              width: 30,
              height: 30,
              child: Center(
                child: Icon(
                  CupertinoIcons.sparkles,
                  size: 14.5,
                  color: t.isDark ? t.primaryHi : t.primary,
                ),
              ),
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Text(
                      '主代理',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        letterSpacing: -0.2,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        effectiveTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.0,
                          color: t.text2,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 1.5),
                Text(
                  [
                    if (effectiveModel != null) effectiveModel,
                    '派生 $totalCount 个子代理',
                    if (!supportsStreams) '只读层级',
                  ].join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.0,
                    color: t.text3,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              GrassBagStatusDot(
                color: runningCount > 0 ? t.primary : t.ok,
                size: 6.0,
                pulsing: supportsStreams && runningCount > 0 && !reduceMotion,
              ),
              const SizedBox(width: 5),
              Text(
                runningCount > 0 ? '协作中' : '已收敛',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: runningCount > 0
                      ? (t.isDark ? t.primaryHi : t.primary)
                      : t.ok,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _TopologyBranchPainter extends CustomPainter {
  const _TopologyBranchPainter({
    required this.tokens,
    required this.glassTier,
    required this.reduceTransparency,
    required this.highContrast,
    required this.depth,
    required this.indentStep,
    required this.topGap,
    required this.isLastSibling,
    required this.ancestorHasNextSibling,
    required this.accentActive,
    required this.nodeStatusKind,
  });

  final GrassBagTokens tokens;
  final GrassBagGlassTier glassTier;
  final bool reduceTransparency;
  final bool highContrast;
  final int depth;
  final double indentStep;
  final double topGap;
  final bool isLastSibling;
  final List<bool> ancestorHasNextSibling;
  final bool accentActive;
  final SubagentNodeStatusKind nodeStatusKind;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0 || depth <= 0) return;

    final isSolid = glassTier == GrassBagGlassTier.solid || reduceTransparency;
    final baseStrokeColor = highContrast
        ? tokens.sepStrong
        : (tokens.isDark
            ? Colors.white.withValues(alpha: isSolid ? 0.22 : 0.16)
            : Colors.black.withValues(alpha: isSolid ? 0.20 : 0.15));
    final activeStrokeColor = highContrast
        ? (tokens.isDark ? tokens.primaryHi : tokens.primary)
        : (tokens.isDark
            ? tokens.primaryHi.withValues(alpha: isSolid ? 0.52 : 0.42)
            : tokens.primary.withValues(alpha: isSolid ? 0.46 : 0.36));
    final strokeWidth = highContrast ? 1.4 : 1.0;

    final guidePaint = Paint()
      ..color = baseStrokeColor
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final branchPaint = Paint()
      ..color = accentActive ? activeStrokeColor : baseStrokeColor
      ..strokeWidth = strokeWidth
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    // Draw continuous vertical rails for ancestor levels that have remaining siblings.
    final maxColumns = math.max(1, (size.width / indentStep).floor());
    final usableAncestors = math.min(ancestorHasNextSibling.length, maxColumns - 1);
    for (var col = 0; col < usableAncestors; col++) {
      if (!ancestorHasNextSibling[col]) continue;
      final x = (col * indentStep) + (indentStep * 0.42);
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), guidePaint);
    }

    // Current node's branch trunk & smooth rounded elbow into card header center.
    final elbowColX = math.max(5.5, size.width - (indentStep * 0.58));
    final branchY = math.min(topGap + 22.0, size.height * 0.45);
    final endX = size.width - 2.0;
    final radius = math.min(7.5, math.max(2.0, (endX - elbowColX) * 0.65));

    // Seamless vertical segment starting from top edge of row (`y = 0`).
    canvas.drawLine(
      Offset(elbowColX, 0),
      Offset(elbowColX, branchY - radius),
      branchPaint,
    );

    // Continue vertical rail seamlessly to bottom edge if this node has following siblings.
    if (!isLastSibling) {
      canvas.drawLine(
        Offset(elbowColX, branchY - radius),
        Offset(elbowColX, size.height),
        guidePaint,
      );
    }

    // Rounded 90° elbow path into the card edge.
    final elbowPath = Path()
      ..moveTo(elbowColX, branchY - radius)
      ..quadraticBezierTo(elbowColX, branchY, elbowColX + radius, branchY)
      ..lineTo(endX, branchY);
    canvas.drawPath(elbowPath, branchPaint);

    // Subtle terminal dot at branch junction.
    final dotColor = switch (nodeStatusKind) {
      SubagentNodeStatusKind.running =>
        tokens.isDark ? tokens.primaryHi : tokens.primary,
      SubagentNodeStatusKind.waiting => tokens.warn,
      SubagentNodeStatusKind.completed => tokens.ok.withValues(alpha: 0.78),
      SubagentNodeStatusKind.failed => tokens.err,
      SubagentNodeStatusKind.interrupted => tokens.warn,
    };
    canvas.drawCircle(
      Offset(endX, branchY),
      2.1,
      Paint()
        ..color = dotColor
        ..style = PaintingStyle.fill,
    );
  }

  @override
  bool shouldRepaint(covariant _TopologyBranchPainter oldDelegate) {
    return oldDelegate.tokens.isDark != tokens.isDark ||
        oldDelegate.tokens.primary != tokens.primary ||
        oldDelegate.tokens.primaryHi != tokens.primaryHi ||
        oldDelegate.tokens.sepStrong != tokens.sepStrong ||
        oldDelegate.glassTier != glassTier ||
        oldDelegate.reduceTransparency != reduceTransparency ||
        oldDelegate.highContrast != highContrast ||
        oldDelegate.depth != depth ||
        oldDelegate.indentStep != indentStep ||
        oldDelegate.topGap != topGap ||
        oldDelegate.isLastSibling != isLastSibling ||
        oldDelegate.accentActive != accentActive ||
        oldDelegate.nodeStatusKind != nodeStatusKind ||
        oldDelegate.ancestorHasNextSibling.length != ancestorHasNextSibling.length;
  }
}

class _SubagentTopologyCard extends StatelessWidget {
  const _SubagentTopologyCard({
    required this.node,
    required this.statusKind,
    required this.supportsStreams,
    required this.tailExpanded,
    required this.hasTail,
    required this.onToggleTail,
    required this.onPrompt,
    required this.onInterrupt,
    required this.onInspect,
  });

  final SubagentTopologyNode node;
  final SubagentNodeStatusKind statusKind;
  final bool supportsStreams;
  final bool tailExpanded;
  final bool hasTail;
  final VoidCallback? onToggleTail;
  final VoidCallback? onPrompt;
  final VoidCallback? onInterrupt;
  final VoidCallback? onInspect;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final highContrast = MediaQuery.highContrastOf(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid ||
        reduceTransparency ||
        highContrast;
    final item = node.item;
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    final isRunning = statusKind == SubagentNodeStatusKind.running;
    final isWaiting = statusKind == SubagentNodeStatusKind.waiting;
    final isFailed = statusKind == SubagentNodeStatusKind.failed;
    final isInterrupted = statusKind == SubagentNodeStatusKind.interrupted;

    final statusColor = switch (statusKind) {
      SubagentNodeStatusKind.running => t.isDark ? t.primaryHi : t.primary,
      SubagentNodeStatusKind.waiting => t.warn,
      SubagentNodeStatusKind.completed => t.ok,
      SubagentNodeStatusKind.failed => t.err,
      SubagentNodeStatusKind.interrupted => t.warn,
    };

    final statusLabel = switch (statusKind) {
      SubagentNodeStatusKind.running => '运行中',
      SubagentNodeStatusKind.waiting => '等待中',
      SubagentNodeStatusKind.completed => '已完成',
      SubagentNodeStatusKind.failed => '失败',
      SubagentNodeStatusKind.interrupted => '已中断',
    };

    final roleLabel = item.role.trim().toLowerCase() == 'subagent'
        ? '协作子代理'
        : item.role.trim();
    final metaLine = [
      if (roleLabel.isNotEmpty) roleLabel,
      if (item.model.trim().isNotEmpty) item.model.trim(),
      if (item.durationLabel.trim().isNotEmpty) item.durationLabel.trim(),
      if (node.childCount > 0) '${node.childCount} 子任务',
      if (node.wasDepthClamped) 'L${node.logicalDepth + 1}',
    ].join(' · ');

    final hasActions = onPrompt != null ||
        onInterrupt != null ||
        onInspect != null ||
        onToggleTail != null;

    final dividerColor = highContrast
        ? t.sepStrong
        : (isSolid
            ? t.sep
            : (t.isDark
                ? Colors.white.withValues(alpha: 0.08)
                : Colors.black.withValues(alpha: 0.07)));

    return GrassBagFresnelGlassSurface(
      borderRadius: 18,
      elevated: false,
      paintTopSheen: false,
      tintColor: isSolid ? t.cardSolid : null,
      padding: const EdgeInsets.fromLTRB(13, 10.5, 13, 8.5),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              GrassBagStatusDot(
                color: statusColor,
                size: 7.0,
                pulsing: supportsStreams && (isRunning || isWaiting) && !reduceMotion,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  item.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14.2,
                    fontWeight: FontWeight.w600,
                    letterSpacing: -0.22,
                    color: t.text,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              _QuietStatusTag(
                label: statusLabel,
                color: statusColor,
                muted: isFailed || isInterrupted ? false : !isRunning && !isWaiting,
              ),
            ],
          ),
          if (metaLine.isNotEmpty) ...[
            const SizedBox(height: 3),
            Padding(
              padding: const EdgeInsets.only(left: 15),
              child: Text(
                metaLine,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.2,
                  color: t.text3,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
          if (item.taskSummary.trim().isNotEmpty) ...[
            const SizedBox(height: 7),
            Text(
              item.taskSummary.trim(),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12.8,
                height: 1.4,
                color: t.text,
              ),
            ),
          ],
          if (item.worktreeBranch != null && item.worktreeBranch!.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  CupertinoIcons.tuningfork,
                  size: 11.5,
                  color: t.text3,
                ),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    item.worktreeBranch!.trim(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.0,
                      fontFamily: 'SFMono',
                      fontFamilyFallback: const ['monospace', 'HiraginoSansGB'],
                      color: t.text3,
                    ),
                  ),
                ),
              ],
            ),
          ],
          if (supportsStreams)
            GrassBagSmoothDisclosure(
              expanded: tailExpanded,
              duration: const Duration(milliseconds: 180),
              child: Padding(
                padding: const EdgeInsets.only(top: 6.5),
                child: SubagentLiveTailWell(
                  key: ValueKey('subagent-tail-well-${item.id}'),
                  rawOutput: item.outputPreview,
                  isLive: isRunning,
                  maxLines: 3,
                ),
              ),
            ),
          if (hasActions) ...[
            const SizedBox(height: 7.5),
            Container(
              height: highContrast ? 1.0 : 0.5,
              color: dividerColor,
            ),
            const SizedBox(height: 5),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (onToggleTail != null)
                  _CompactInlineAction(
                    key: ValueKey('subagent-tail-toggle-${item.id}'),
                    icon: tailExpanded
                        ? CupertinoIcons.chevron_up
                        : CupertinoIcons.text_alignleft,
                    label: tailExpanded ? '收起尾窗' : '实时尾窗',
                    color: tailExpanded
                        ? (t.isDark ? t.primaryHi : t.primary)
                        : t.text2,
                    onTap: onToggleTail!,
                  ),
                if (onPrompt != null)
                  _CompactInlineAction(
                    key: ValueKey('subagent-prompt-action-${item.id}'),
                    icon: CupertinoIcons.chat_bubble_text,
                    label: '补充指令',
                    color: t.isDark ? t.primaryHi : t.primary,
                    onTap: onPrompt!,
                  ),
                if (onInterrupt != null)
                  _CompactInlineAction(
                    key: ValueKey('subagent-interrupt-action-${item.id}'),
                    icon: CupertinoIcons.stop_circle,
                    label: '中断',
                    color: t.err,
                    onTap: onInterrupt!,
                  ),
                if (onInspect != null)
                  _CompactInlineAction(
                    key: ValueKey('subagent-inspect-action-${item.id}'),
                    icon: CupertinoIcons.arrow_up_right,
                    label: '查看详情',
                    color: t.text2,
                    onTap: onInspect!,
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _QuietStatusTag extends StatelessWidget {
  const _QuietStatusTag({
    required this.label,
    required this.color,
    this.muted = false,
  });

  final String label;
  final Color color;
  final bool muted;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final highContrast = MediaQuery.highContrastOf(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid ||
        reduceTransparency ||
        highContrast;
    final bg = muted
        ? (t.isDark
            ? (isSolid
                ? Color.lerp(t.cardSolid, Colors.white, 0.09)!
                : Colors.white.withValues(alpha: 0.065))
            : (isSolid
                ? Color.lerp(t.cardSolid, Colors.black, 0.055)!
                : Colors.black.withValues(alpha: 0.045)))
        : (isSolid
            ? Color.alphaBlend(
                color.withValues(alpha: t.isDark ? 0.20 : 0.13),
                t.cardSolid,
              )
            : color.withValues(alpha: t.isDark ? 0.16 : 0.10));
    final fg = muted ? t.text2 : color;

    return DecoratedBox(
      decoration: ShapeDecoration(
        color: bg,
        shadows: const [],
        shape: StadiumBorder(
          side: highContrast
              ? BorderSide(color: t.sepStrong, width: 1.0)
              : BorderSide.none,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2.5),
        child: Text(
          label,
          maxLines: 1,
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.05,
            color: fg,
          ),
        ),
      ),
    );
  }
}

class _CompactInlineAction extends StatelessWidget {
  const _CompactInlineAction({
    super.key,
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      child: GrassBagSpringTap(
        onTap: onTap,
        pressedScale: 0.95,
        enablePointerGlow: false,
        haptic: true,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 3),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 12.5, color: color),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: 11.8,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.1,
                  color: color,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Recessed monospaced micro-well rendering the most recent 3 lines of live
/// thinking/tool output with built-in coalescing throttle so rapid streaming
/// updates never drop frames.
class SubagentLiveTailWell extends StatefulWidget {
  const SubagentLiveTailWell({
    super.key,
    required this.rawOutput,
    this.isLive = false,
    this.maxLines = 3,
    this.throttleInterval = const Duration(milliseconds: 120),
  });

  final String rawOutput;
  final bool isLive;
  final int maxLines;
  final Duration throttleInterval;

  @override
  State<SubagentLiveTailWell> createState() => _SubagentLiveTailWellState();
}

class _SubagentLiveTailWellState extends State<SubagentLiveTailWell> {
  late List<String> _visibleLines;
  DateTime _lastCommitAt = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _pendingTimer;
  String? _queuedOutput;

  @override
  void initState() {
    super.initState();
    _visibleLines = extractSubagentTailLines(
      widget.rawOutput,
      maxLines: widget.maxLines,
    );
    _lastCommitAt = DateTime.now();
  }

  @override
  void didUpdateWidget(covariant SubagentLiveTailWell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.rawOutput == widget.rawOutput &&
        oldWidget.maxLines == widget.maxLines) {
      return;
    }

    final now = DateTime.now();
    final elapsed = now.difference(_lastCommitAt);
    if (elapsed >= widget.throttleInterval || widget.throttleInterval <= Duration.zero) {
      _pendingTimer?.cancel();
      _pendingTimer = null;
      _queuedOutput = null;
      _visibleLines = extractSubagentTailLines(
        widget.rawOutput,
        maxLines: widget.maxLines,
      );
      _lastCommitAt = now;
    } else {
      _queuedOutput = widget.rawOutput;
      _pendingTimer ??= Timer(widget.throttleInterval - elapsed, () {
        _pendingTimer = null;
        if (!mounted) return;
        final latest = _queuedOutput;
        _queuedOutput = null;
        if (latest == null) return;
        setState(() {
          _visibleLines = extractSubagentTailLines(
            latest,
            maxLines: widget.maxLines,
          );
          _lastCommitAt = DateTime.now();
        });
      });
    }
  }

  @override
  void dispose() {
    _pendingTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_visibleLines.isEmpty) return const SizedBox.shrink();
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final highContrast = MediaQuery.highContrastOf(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid ||
        reduceTransparency ||
        highContrast;
    final isFrosted = !isSolid && ambientTier == GrassBagGlassTier.frosted;
    final wellBg = t.isDark
        ? (isSolid
            ? Color.lerp(t.cardSolid, Colors.black, 0.28)!
            : Colors.black.withValues(alpha: isFrosted ? 0.24 : 0.26))
        : (isSolid
            ? Color.lerp(t.cardSolid, Colors.black, 0.06)!
            : Colors.black.withValues(alpha: isFrosted ? 0.05 : 0.04));
    final activeAccent = t.isDark ? t.primaryHi : t.primary;

    return SizedBox(
      width: double.infinity,
      child: DecoratedBox(
        decoration: ShapeDecoration(
          color: wellBg,
          shadows: const [],
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(11),
            side: highContrast
                ? BorderSide(color: t.sepStrong, width: 1.0)
                : BorderSide.none,
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 7, 10, 8),
          child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Text(
                widget.isLive ? '实时尾窗' : '输出尾段',
                style: TextStyle(
                  fontSize: 10.0,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.05,
                  color: widget.isLive ? activeAccent : t.text3,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '最近 ${_visibleLines.length} 行',
                style: TextStyle(
                  fontSize: 10.0,
                  color: t.text3,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 4.5),
          for (var i = 0; i < _visibleLines.length; i++) ...[
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                SizedBox(
                  width: 9,
                  child: i == _visibleLines.length - 1
                      ? Text(
                          '>',
                          style: TextStyle(
                            fontSize: 10.8,
                            height: 1.44,
                            fontFamily: 'SFMono',
                            fontFamilyFallback: const ['monospace'],
                            fontWeight: FontWeight.w700,
                            color: widget.isLive ? activeAccent : t.text2,
                          ),
                        )
                      : Center(
                          child: DecoratedBox(
                            decoration: ShapeDecoration(
                              color: t.text3.withValues(alpha: 0.58),
                              shape: const CircleBorder(),
                            ),
                            child: const SizedBox(width: 3.0, height: 3.0),
                          ),
                        ),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(
                    _visibleLines[i],
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10.9,
                      height: 1.44,
                      fontFamily: 'SFMono',
                      fontFamilyFallback: const ['monospace', 'HiraginoSansGB'],
                      color: i == _visibleLines.length - 1 ? t.text : t.text2,
                    ),
                  ),
                ),
              ],
            ),
          ],
          ],
        ),
      ),
    ),
    );
  }
}
