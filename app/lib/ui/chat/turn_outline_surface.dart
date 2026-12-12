import 'package:flutter/material.dart';
import 'package:gbridge_client/gbridge_client.dart'
    show NormalizedTurn, ToolStep;

import '../../ui_adapter/surface_host.dart';
import '../../ui_adapter/surface_tree.dart';

typedef GbOutlineEntry = ({int index, NormalizedTurn turn, String prompt});

/// Shared preview policy. Keep file names and tool arguments out of the IR;
/// only the count and the first visible line belong in a chat outline.
({String summary, int modCount}) gbTurnDigest(NormalizedTurn turn) {
  final prose = turn.combinedAssistantProse.trim();
  var summary = '';
  for (var offset = 0; offset < prose.length;) {
    final newline = prose.indexOf('\n', offset);
    final line = prose.substring(offset, newline < 0 ? null : newline).trim();
    final clean = line
        .replaceFirst(RegExp(r'^#{1,6}\s+'), '')
        .replaceAll(RegExp(r'\*\*|\x60'), '')
        .trim();
    if (clean.isNotEmpty) {
      summary = clean;
      break;
    }
    if (newline < 0) break;
    offset = newline + 1;
  }
  final modCount = turn.deliverables.length +
      turn.steps.whereType<ToolStep>().where((s) {
        final n = s.name.toLowerCase();
        return n.contains('edit') || n.contains('write') || n.contains('patch');
      }).length;
  return (summary: summary, modCount: modCount);
}

String _preview(String text, int max) {
  final chars = text.characters;
  return chars.skip(max).isEmpty ? text : '${chars.take(max)}…';
}

/// One bounded content surface, not a PlatformView per message. Abandon the
/// projection entirely for long transcripts and retain the lazy Flutter list.
Widget gbTurnOutline({
  required BuildContext context,
  required Map<String, int> identities,
  required List<GbOutlineEntry> entries,
  required String? current,
  required bool hasMore,
  required bool loading,
  required VoidCallback onMore,
  required ValueChanged<String> onJump,
  required WidgetBuilder fallback,
}) {
  if (GbPageScope.of(context) == null ||
      entries.isEmpty ||
      entries.length > 160) {
    return fallback(context);
  }
  final children = <GbElementNode>[];
  if (hasMore) {
    children.add(GbElementNode(
      id: const GbNodeId('older'),
      kind: GbElement.button,
      props: {
        'disabled': loading,
        'fullWidth': true,
        'icon': 'arrow.up.circle',
        'title': loading ? '正在加载更早记录…' : '加载更早提问记录',
      },
      handlers: {GbInput.press: (_) => onMore()},
    ));
  }
  for (var i = 0; i < entries.length; i++) {
    final entry = entries[i];
    final turn = entry.turn;
    final local = identities.putIfAbsent(turn.turnId, () => identities.length);
    final digest = gbTurnDigest(turn);
    final selected = turn.turnId == current;
    final failed = turn.status == 'error';
    final prompt = _preview(entry.prompt, 160).replaceAll('\n', ' ');
    final summary = [
      if (selected) '当前',
      if (turn.isStreaming) '生成中',
      if (failed) '出错',
      if (digest.modCount > 0) '改动 ${digest.modCount}',
      if (digest.summary.isNotEmpty) _preview(digest.summary, 96),
    ].join(' · ');
    children.add(GbElementNode(
      id: GbNodeId('turn:$local'),
      kind: GbElement.item,
      props: {
        'title': '${i + 1}. $prompt',
        'subtitle': summary,
        'selected': selected,
        'warn': failed,
        'preview': true,
      },
      handlers: {GbInput.press: (_) => onJump(turn.turnId)},
    ));
  }
  try {
    return GbSurfaceHost(
      owner: context,
      tree: GbSurfaceTree(GbElementNode(
        id: const GbNodeId('outline'),
        kind: GbElement.page,
        children: children,
      )),
      fallback: fallback,
    );
  } on FormatException {
    return fallback(context);
  }
}
