import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';

import '../../state/app_state.dart';
import '../../state/approval_policy.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import 'grassbag_sheets.dart';

/// A second step for *broader* grants only. Pin both the transport and the
/// exact request: a reused ID after reconnect is not the same user decision.
Future<bool> confirmSessionApproval(
  BuildContext context,
  PendingInteraction request, {
  required String target,
  required bool inChat,
  String? prefix,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final ctrl = container.read(appProvider.notifier);
  final original = container.read(appProvider);
  final client = ctrl.liveClient;
  final tool = sessionApprovalTool(request);
  if (tool == null ||
      client == null ||
      original.isTemporaryChat ||
      !original.isDshConnected ||
      !original.pendingInteractions.contains(request)) {
    return false;
  }
  final sid = request.sessionId!;
  final title = original.sessions.where((s) => s.id == sid).firstOrNull?.title;
  final name = title == null || title.trim().isEmpty ? sid : title;
  final rule = prefix == null ? '工具「$tool」' : '以「$prefix」开头的命令';
  final ok = await showGrassBagConfirmDialog(
    context,
    title: '允许本会话后续请求？',
    message: '主机：${original.activeHost.name}\n会话：$name\n本次：$target\n\n'
        '允许本次，并在此会话中允许后续$rule。即使目标或参数不同，也可能不再询问。',
    confirmLabel: '本会话允许',
    cancelLabel: '取消',
    isDestructive: true,
  );
  if (!ok || !context.mounted) return false;
  final now = container.read(appProvider);
  final current = now.isDshConnected &&
      identical(client, ctrl.liveClient) &&
      now.activeHostId == original.activeHostId &&
      now.activeSessionId == original.activeSessionId &&
      now.sessionRenderGen == original.sessionRenderGen &&
      now.liveCapabilities?.bootId == original.liveCapabilities?.bootId &&
      !now.isTemporaryChat &&
      now.pendingInteractions.contains(request) &&
      (!inChat || now.pendingApprovalInteractionId == request.id);
  if (!current) ctrl.showToast('审批请求已变化，请重新核对', tone: ToastTone.warn);
  return current;
}

/// Identical actions, labels and touch targets in the inbox and the composer.
/// No scoped grant is made merely by opening the secondary action.
class ApprovalActions extends ConsumerStatefulWidget {
  const ApprovalActions({
    super.key,
    required this.request,
    required this.target,
    required this.tier,
    required this.busy,
    required this.onDecision,
    this.onViewChat,
    this.highRisk = false,
  });

  final PendingInteraction? request;
  final String target;
  final GrassBagGlassTier tier;
  final bool busy;
  final Future<void> Function(String decision) onDecision;
  final VoidCallback? onViewChat;
  final bool highRisk;

  @override
  ConsumerState<ApprovalActions> createState() => _ApprovalActionsState();
}

class _ApprovalActionsState extends ConsumerState<ApprovalActions> {
  bool _sending = false;

  Future<void> _decide(String decision) async {
    final request = widget.request;
    if (_sending || widget.busy || request == null) return;
    final inChat = widget.onViewChat == null;
    bool active() {
      if (!mounted || request != widget.request) return false;
      final s = ref.read(appProvider);
      return s.isDshConnected &&
          s.pendingInteractions.contains(request) &&
          (!inChat || s.pendingApprovalInteractionId == request.id);
    }

    if (!active()) return;
    _sending = true;
    try {
      if (decision == 'always' &&
          !await confirmSessionApproval(context, request,
              target: widget.target, inChat: inChat)) {
        return;
      }
      if (active()) await widget.onDecision(decision);
    } finally {
      _sending = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final (connected, temporary) = ref.watch(
      appProvider.select((s) => (s.isDshConnected, s.isTemporaryChat)),
    );
    final t = GrassBagTokens.of(context);
    final enabled = connected && !widget.busy && widget.request != null;
    final session = !temporary &&
        !widget.highRisk &&
        !approvalRequiresOneOff(widget.target) &&
        sessionApprovalTool(widget.request) != null;
    final font = MediaQuery.textScalerOf(context).scale(14);
    final height = math.max(48.0, font * 1.55 + 10);
    Widget accessible(String label, VoidCallback? action, Widget child) =>
        Semantics(
          label: label,
          button: true,
          enabled: action != null,
          onTap: action,
          excludeSemantics: true,
          child: child,
        );

    final allowText = widget.highRisk ? '确认本次执行' : '仅本次允许';
    final allow = enabled ? () => unawaited(_decide('allow')) : null;
    final deny = enabled ? () => unawaited(_decide('deny')) : null;
    final primary = accessible(
        allowText,
        allow,
        GrassBagPrimaryGlassButton(
          label: widget.busy ? '处理中…' : allowText,
          color: widget.highRisk ? t.err : null,
          foregroundColor: widget.highRisk ? Colors.white : null,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          height: height,
          tier: widget.tier,
          insideGlass: true,
          enabled: enabled,
          onTap: allow,
        ));
    final reject = accessible(
        '拒绝',
        deny,
        GrassBagSecondaryGlassButton(
          label: '拒绝',
          height: height,
          tier: widget.tier,
          insideGlass: true,
          padding: const EdgeInsets.symmetric(horizontal: 6),
          enabled: enabled,
          onTap: deny,
        ));

    Widget secondary(String label, String hint, VoidCallback? action) =>
        accessible(
            hint,
            action,
            TextButton(
              onPressed: action,
              style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                minimumSize: const Size(0, 48),
                foregroundColor: t.primary,
                disabledForegroundColor: t.text3,
              ),
              child: Text(label,
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                      fontSize: 13.5, fontWeight: FontWeight.w600)),
            ));
    final links = <Widget>[
      if (session)
        secondary('本会话允许', '本会话允许，查看范围并确认',
            enabled ? () => unawaited(_decide('always')) : null),
      if (widget.onViewChat != null)
        secondary('前往对话', '前往对话查看请求', widget.onViewChat),
    ];
    return LayoutBuilder(builder: (_, box) {
      final stacked = box.maxWidth < font * 10 + 38;
      return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (stacked) ...[primary, const SizedBox(height: 6), reject] else
              Row(children: [
                Expanded(flex: 3, child: primary),
                const SizedBox(width: 8),
                Expanded(flex: 2, child: reject),
              ]),
            if (links.length == 2 && !stacked)
              Row(children: [for (final link in links) Expanded(child: link)])
            else
              ...links,
          ]);
    });
  }
}
