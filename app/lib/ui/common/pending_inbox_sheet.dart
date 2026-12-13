import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import 'grassbag_sheets.dart';

/// Opens the consolidated Pending Inbox modal sheet gathering all actionable items:
/// - Pending approvals & dynamic plugin authorizations (across all sessions on the host)
/// - Pending user questions
/// - Failed background jobs
/// - Unsent / offline outbox messages
Future<void> showPendingInboxSheet(
  BuildContext context,
  WidgetRef ref, {
  VoidCallback? onOpenJobs,
  VoidCallback? onOpenHosts,
  VoidCallback? onNavigateToChat,
}) {
  return showGrassBagSheet<void>(
    context,
    title: '待处理收件箱',
    subtitle: '集中处理当前主机的待审批、待回答、失败任务与未发送消息',
    icon: CupertinoIcons.tray_fill,
    expandable: true,
    bodyBuilder: (_) => _PendingInboxSheetBody(
      onOpenJobs: onOpenJobs,
      onOpenHosts: onOpenHosts,
      onNavigateToChat: onNavigateToChat,
    ),
  );
}

class _PendingInboxSheetBody extends ConsumerStatefulWidget {
  const _PendingInboxSheetBody({
    this.onOpenJobs,
    this.onOpenHosts,
    this.onNavigateToChat,
  });

  final VoidCallback? onOpenJobs;
  final VoidCallback? onOpenHosts;
  final VoidCallback? onNavigateToChat;

  @override
  ConsumerState<_PendingInboxSheetBody> createState() => _PendingInboxSheetBodyState();
}

class _PendingInboxSheetBodyState extends ConsumerState<_PendingInboxSheetBody> {
  final Set<String> _busyInteractionIds = <String>{};
  final Set<String> _expandedInteractionIds = <String>{};

  String _sessionTitle(Map<String, String> sessionTitles, String? sid) {
    if (sid == null || sid.isEmpty) return '当前主机';
    final matchedTitle = sessionTitles[sid]?.trim() ?? '';
    if (matchedTitle.isNotEmpty) {
      return matchedTitle;
    }
    return sid.length > 16 ? '${sid.substring(0, 14)}…' : sid;
  }

  String _interactionSummary(PendingInteraction item) {
    final p = item.payload;
    if (item.kind == 'user_questions') {
      final qs = p['questions'];
      if (qs is List && qs.isNotEmpty && qs.first is Map) {
        final qMap = qs.first as Map;
        final text = (qMap['question'] ?? qMap['title'] ?? qMap['text'] ?? '').toString().trim();
        final countPrefix = qs.length > 1 ? '（共 ${qs.length} 题）' : '';
        if (text.isNotEmpty) return '$countPrefix$text';
      }
      return (p['title'] ?? p['prompt'] ?? '助手正在等待你的回答').toString();
    }
    if (item.kind == 'cordis_run') {
      final name = (p['pluginName'] ?? p['name'] ?? '动态插件').toString();
      final reason = (p['summary'] ?? p['reason'] ?? '请求运行动态插件').toString();
      return '$name · $reason';
    }
    final args = p['args'] is Map ? p['args'] as Map : (p['input'] is Map ? p['input'] as Map : null);
    final cmd = (p['command'] ?? args?['command'] ?? args?['cmd'])?.toString().trim();
    final targetPath = (p['file_path'] ??
            p['filePath'] ??
            p['path'] ??
            args?['file_path'] ??
            args?['filePath'] ??
            args?['path'])
        ?.toString()
        .trim();
    final tool = (p['tool'] ?? p['toolName'] ?? p['name'] ?? '').toString().trim();
    if (cmd != null && cmd.isNotEmpty) {
      return (targetPath != null && targetPath.isNotEmpty && !cmd.contains(targetPath))
          ? '$cmd\n目标：$targetPath'
          : cmd;
    }
    final desc = (p['description'] ?? p['reason'] ?? p['title'] ?? '').toString().trim();
    if (targetPath != null && targetPath.isNotEmpty) {
      final prefix = tool.isNotEmpty ? '$tool · ' : '';
      return '$prefix$targetPath${desc.isNotEmpty ? '\n$desc' : ''}';
    }
    if (tool.isNotEmpty && desc.isNotEmpty) return '$tool · $desc';
    if (tool.isNotEmpty) return '请求执行 $tool';
    if (desc.isNotEmpty) return desc;
    return '等待确认的高危操作';
  }

  Future<void> _resolveApproval(String id, String action) async {
    if (_busyInteractionIds.contains(id)) return;
    setState(() => _busyInteractionIds.add(id));
    try {
      await ref.read(appProvider.notifier).resolveInteractionById(id, action);
    } finally {
      if (mounted) {
        setState(() => _busyInteractionIds.remove(id));
      }
    }
  }

  ({
    List<({String questionId, String label, String desc})> options,
    int hiddenCount,
  }) _extractSingleSelectQuickOptions(PendingInteraction item) {
    final qs = item.payload['questions'];
    if (qs is! List || qs.length != 1 || qs.first is! Map) {
      return (options: const [], hiddenCount: 0);
    }
    final qMap = qs.first as Map;
    final multi = qMap['multiSelect'] == true ||
        qMap['is_multi_select'] == true ||
        qMap['multiple'] == true;
    if (multi) return (options: const [], hiddenCount: 0);
    final qId = (qMap['id'] ?? qMap['questionId'] ?? 'q-0').toString();
    final rawOpts = qMap['options'] ?? qMap['choices'];
    if (rawOpts is! List || rawOpts.isEmpty) {
      return (options: const [], hiddenCount: 0);
    }
    final all = <({String questionId, String label, String desc})>[];
    for (final opt in rawOpts) {
      final label = opt is Map
          ? (opt['label'] ?? opt['title'] ?? opt['value'] ?? '').toString().trim()
          : opt.toString().trim();
      final desc = opt is Map
          ? (opt['description'] ?? opt['subtitle'] ?? '').toString().trim()
          : '';
      if (label.isNotEmpty) {
        all.add((questionId: qId, label: label, desc: desc));
      }
    }
    final shown = all.take(4).toList(growable: false);
    return (
      options: shown,
      hiddenCount: all.length > shown.length ? all.length - shown.length : 0,
    );
  }

  Future<void> _resolveQuickQuestionOption(
    String interactionId,
    String questionId,
    String optionLabel,
  ) async {
    if (_busyInteractionIds.contains(interactionId)) return;
    setState(() => _busyInteractionIds.add(interactionId));
    try {
      await ref.read(appProvider.notifier).resolveUserQuestionById(
        interactionId,
        {
          'answers': [
            {
              'id': questionId,
              'selected': [optionLabel],
            },
          ],
        },
      );
    } finally {
      if (mounted) {
        setState(() => _busyInteractionIds.remove(interactionId));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          isDshConnected: s.isDshConnected,
          pendingInteractionsCount: s.pendingInteractions.length,
          firstInteractionId: s.pendingInteractions.isEmpty ? '' : s.pendingInteractions.first.id,
          failedJobsCount: s.failedJobs.length,
          // The item count alone cannot detect a changed host, a replaced
          // conversation list of the same length, or a stale pending row.
          outbox: s.pendingOutbox,
          outboxHost: s.activeHostId,
          temporary: s.isTemporaryChat,
          sessions: s.pendingOutbox.isEmpty ? null : s.sessions,
          refreshing: s.loadingSessions,
          queuedCount: s.queuedMessages.length,
        ),
      ),
    );
    final fullState = ref.read(appProvider);
    final sessionTitles = <String, String>{
      for (final s in fullState.sessions) s.id: s.title,
    };
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final tier = slice.glassTier;
    final connected = slice.isDshConnected;

    final approvals = fullState.pendingInteractions
        .where((i) => i.kind != 'user_questions')
        .toList(growable: false);
    final questions = fullState.pendingInteractions
        .where((i) => i.kind == 'user_questions')
        .toList(growable: false);
    final failedJobs = fullState.failedJobs;
    final unsentItems = fullState.unsentOutboxForActiveHost;
    bool missing(PendingOutboxItem item) => connected && !fullState.knowsOutboxDestination(item);

    Widget restoreButton(PendingOutboxItem item) {
      if (missing(item)) {
        return GrassBagPrimaryGlassButton(
          label: slice.refreshing ? '刷新中…' : '刷新会话',
          icon: CupertinoIcons.arrow_clockwise,
          height: 36,
          tier: tier,
          insideGlass: true,
          onTap: slice.refreshing ? null : () {
            final now = ref.read(appProvider);
            if (now.activeHostId != item.hostId || now.isTemporaryChat || !now.isDshConnected ||
                now.loadingSessions || !now.pendingOutbox.contains(item)) {
              return;
            }
            unawaited(ctrl.refreshSessionsList());
          },
        );
      }
      return GrassBagPrimaryGlassButton(
        label: '恢复到输入框',
        icon: CupertinoIcons.arrow_uturn_left,
        height: 36,
        tier: tier,
        insideGlass: true,
        onTap: () {
          if (!ctrl.restoreOutboxEntryToDraft(item) || !context.mounted) return;
          Navigator.of(context).pop();
          widget.onNavigateToChat?.call();
        },
      );
    }

    final queuedSessions = ctrl.queuedSessionsForActiveHost();
    final queuedCount = queuedSessions.fold<int>(0, (sum, entry) => sum + entry.items.length);
    final total =
        approvals.length + questions.length + failedJobs.length + unsentItems.length + queuedCount;

    if (total == 0) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            GrassBagSquircleIcon(
              icon: CupertinoIcons.checkmark_seal_fill,
              color: t.ok,
              size: 48,
              iconSize: 24,
            ),
            const SizedBox(height: 12),
            Text(
              '全部已处理',
              style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: t.text),
            ),
            const SizedBox(height: 5),
            Text(
              '当前主机暂无待审批操作、待回答提问、失败任务或未发送草稿。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.5, height: 1.45, color: t.text2),
            ),
          ],
        ),
      );
    }

    Widget sectionHeader(String title, int count, Color color) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 7),
        child: Row(
          children: [
            Text(
              title,
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: t.text2),
            ),
            const SizedBox(width: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 1.5),
              decoration: BoxDecoration(
                color: color.withValues(alpha: t.isDark ? 0.22 : 0.12),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                '$count',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: color,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return AnimatedSize(
      duration: GrassBagMotion.duration(context, const Duration(milliseconds: 180)),
      curve: Curves.easeOutCubic,
      alignment: Alignment.topCenter,
      child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!connected && (approvals.isNotEmpty || questions.isNotEmpty)) ...[
          GrassBagStatusBanner(
            tone: GrassBagBannerTone.warn,
            icon: CupertinoIcons.wifi_exclamationmark,
            title: '当前主机尚未连接',
            message: '审批操作需要实时连接到主机，请先重连后再点击允许或拒绝。',
            padding: const EdgeInsets.all(10),
            borderRadius: 14,
            trailing: GrassBagSecondaryGlassButton(
              label: '重连',
              height: 30,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              tier: tier,
              insideGlass: true,
              accentForeground: true,
              onTap: () => unawaited(ctrl.syncStalledStream(showFeedback: true)),
            ),
          ),
          const SizedBox(height: 10),
        ],

        // 1. Pending Approvals & Dynamic Plugin Authorizations
        if (approvals.isNotEmpty) ...[
          sectionHeader('待审批操作', approvals.length, t.warn),
          for (final item in approvals)
            Builder(
              builder: (_) {
                final busy = _busyInteractionIds.contains(item.id);
                final expanded = _expandedInteractionIds.contains(item.id);
                final summary = _interactionSummary(item);
                final canAlwaysAllow = item.kind != 'cordis_run';
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: GrassBagFresnelGlassSurface(
                    borderRadius: 16,
                    innerWell: true,
                    tintColor: t.warnSoft,
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Icon(
                              item.kind == 'cordis_run'
                                  ? CupertinoIcons.cube_fill
                                  : CupertinoIcons.shield_lefthalf_fill,
                              size: 14,
                              color: t.warn,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                _sessionTitle(
                                  sessionTitles,
                                  item.sessionId ?? item.payload['sessionId']?.toString(),
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2),
                              ),
                            ),
                            if (summary.length > 90 || summary.contains('\n'))
                              Semantics(
                                button: true,
                                label: expanded ? '收起详情' : '展开详情',
                                child: GrassBagSpringTap(
                                  haptic: true,
                                  enablePointerGlow: false,
                                  onTap: () => setState(() {
                                    if (!expanded) {
                                      _expandedInteractionIds.add(item.id);
                                    } else {
                                      _expandedInteractionIds.remove(item.id);
                                    }
                                  }),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                                    child: Text(
                                      expanded ? '收起' : '展开详情',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w600,
                                        color: t.primary,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 5),
                        GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            GrassBagHaptics.selection();
                            setState(() {
                              if (!expanded) {
                                _expandedInteractionIds.add(item.id);
                              } else {
                                _expandedInteractionIds.remove(item.id);
                              }
                            });
                          },
                          child: AnimatedSize(
                            duration: GrassBagMotion.duration(
                              context,
                              GrassBagMotion.disclosureDuration,
                            ),
                            curve: Curves.easeOutCubic,
                            alignment: Alignment.topLeft,
                            child: Text(
                              summary,
                              maxLines: expanded ? null : 3,
                              overflow: expanded ? TextOverflow.visible : TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: item.kind == 'cordis_run' ? null : 'monospace',
                                fontSize: 12,
                                height: 1.38,
                                color: t.text,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            Expanded(
                              child: GrassBagPrimaryGlassButton(
                                label: busy ? '提交中…' : '允许',
                                icon: CupertinoIcons.checkmark_alt,
                                height: 38,
                                tier: tier,
                                insideGlass: true,
                                enabled: connected && !busy,
                                onTap: (!connected || busy)
                                    ? null
                                    : () => unawaited(_resolveApproval(item.id, 'allow')),
                              ),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: GrassBagSecondaryGlassButton(
                                label: '拒绝',
                                icon: CupertinoIcons.xmark,
                                height: 38,
                                tier: tier,
                                insideGlass: true,
                                destructive: true,
                                enabled: connected && !busy,
                                onTap: (!connected || busy)
                                    ? null
                                    : () => unawaited(_resolveApproval(item.id, 'deny')),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 7),
                        Row(
                          children: [
                            if (canAlwaysAllow) ...[
                              Expanded(
                                child: GrassBagSecondaryGlassButton(
                                  label: '本对话始终允许',
                                  icon: CupertinoIcons.checkmark_shield,
                                  height: 34,
                                  tier: tier,
                                  insideGlass: true,
                                  accentForeground: true,
                                  enabled: connected && !busy,
                                  onTap: (!connected || busy)
                                      ? null
                                      : () => unawaited(_resolveApproval(item.id, 'always')),
                                ),
                              ),
                              const SizedBox(width: 8),
                            ],
                            Expanded(
                              child: GrassBagSecondaryGlassButton(
                                label: '前往对话查看',
                                height: 34,
                                tier: tier,
                                insideGlass: true,
                                onTap: () {
                                  Navigator.of(context).pop();
                                  ctrl.openInboxInteraction(item);
                                  widget.onNavigateToChat?.call();
                                },
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                );
              },
            ),
          const SizedBox(height: 6),
        ],

        // 2. Pending User Questions
        if (questions.isNotEmpty) ...[
          sectionHeader('待回答提问', questions.length, t.primary),
          for (final item in questions) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: GrassBagFresnelGlassSurface(
                borderRadius: 16,
                innerWell: true,
                tintColor: t.primarySoft,
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(CupertinoIcons.question_circle_fill, size: 14, color: t.primary),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            _sessionTitle(
                              sessionTitles,
                              item.sessionId ?? item.payload['sessionId']?.toString(),
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(
                      _interactionSummary(item),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, height: 1.4, color: t.text),
                    ),
                      () {
                      final extracted = _extractSingleSelectQuickOptions(item);
                      final quickOpts = extracted.options;
                      final hiddenCount = extracted.hiddenCount;
                      final qBusy = _busyInteractionIds.contains(item.id);
                      if (quickOpts.isEmpty) return const SizedBox.shrink();
                      return Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final opt in quickOpts)
                              GrassBagSpringTap(
                                haptic: true,
                                enabled: connected && !qBusy,
                                onTap: () async {
                                  if (!connected || qBusy) return;
                                  if (opt.label.length > 18 || opt.desc.isNotEmpty) {
                                    final detail = opt.desc.isNotEmpty
                                        ? '${opt.label}\n\n${opt.desc}'
                                        : opt.label;
                                    final ok = await showGrassBagConfirmDialog(
                                      context,
                                      title: '确认提交此回答？',
                                      message: detail,
                                      confirmLabel: '确认提交',
                                    );
                                    if (!ok || !mounted) return;
                                  }
                                  unawaited(
                                    _resolveQuickQuestionOption(
                                      item.id,
                                      opt.questionId,
                                      opt.label,
                                    ),
                                  );
                                },
                                child: GrassBagFresnelGlassSurface(
                                  isPill: true,
                                  innerWell: true,
                                  interactive: true,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 5,
                                  ),
                                  child: Text(
                                    opt.label,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                      color: connected ? t.primary : t.text3,
                                    ),
                                  ),
                                ),
                              ),
                            if (hiddenCount > 0)
                              GrassBagSpringTap(
                                haptic: true,
                                onTap: () {
                                  Navigator.of(context).pop();
                                  ctrl.openInboxInteraction(item);
                                  widget.onNavigateToChat?.call();
                                },
                                child: GrassBagFresnelGlassSurface(
                                  isPill: true,
                                  innerWell: true,
                                  interactive: true,
                                  tintColor: t.fill1,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 5,
                                  ),
                                  child: Text(
                                    '+$hiddenCount 更多选项…',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                      color: t.text2,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      );
                    }(),
                    const SizedBox(height: 9),
                    GrassBagPrimaryGlassButton(
                      label: '前往回答',
                      icon: CupertinoIcons.arrow_right_circle_fill,
                      height: 38,
                      tier: tier,
                      insideGlass: true,
                      onTap: () {
                        Navigator.of(context).pop();
                        ctrl.openInboxInteraction(item);
                        widget.onNavigateToChat?.call();
                      },
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 6),
        ],

        // 3. Failed Background Jobs
        if (failedJobs.isNotEmpty) ...[
          sectionHeader('失败的后台任务', failedJobs.length, t.err),
          for (final job in failedJobs) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: GrassBagFresnelGlassSurface(
                borderRadius: 16,
                innerWell: true,
                tintColor: t.errSoft,
                padding: const EdgeInsets.all(12),
                child: Row(
                  children: [
                    Icon(CupertinoIcons.exclamationmark_triangle_fill, size: 16, color: t.err),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            job.command.trim().isNotEmpty ? job.command.trim() : job.id,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: t.text,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '状态：${job.status}${job.startedAtLabel.isNotEmpty ? ' · ${job.startedAtLabel}' : ''}',
                            style: TextStyle(fontSize: 11, color: t.err),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    GrassBagSecondaryGlassButton(
                      label: '查看任务',
                      height: 34,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      tier: tier,
                      insideGlass: true,
                      onTap: () {
                        Navigator.of(context).pop();
                        if (widget.onOpenJobs != null) {
                          widget.onOpenJobs!();
                        } else {
                          ctrl.handleNotificationOpened({'kind': 'job', 'jobId': job.id});
                        }
                      },
                    ),
                  ],
                ),
              ),
            ),
          ],
          const SizedBox(height: 6),
        ],

        // 3.5. Active & Background Queued Messages
        if (queuedSessions.isNotEmpty) ...[
          sectionHeader('待发排队消息', queuedCount, t.primary),
          for (final entry in queuedSessions)
            for (final q in entry.items)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: GrassBagFresnelGlassSurface(
                  borderRadius: 16,
                  innerWell: true,
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Icon(
                            q.mode == 'steer'
                                ? CupertinoIcons.arrow_turn_down_right
                                : CupertinoIcons.clock,
                            size: 13,
                            color: t.primary,
                          ),
                          const SizedBox(width: 5),
                          Expanded(
                            child: Text(
                              '${entry.sessionTitle} · ${q.mode == 'steer' ? '插话引导' : '本轮后排队'}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                color: t.text2,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 5),
                      Text(
                        q.cleanDisplayText,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 12.5, height: 1.4, color: t.text),
                      ),
                      const SizedBox(height: 9),
                      Row(
                        children: [
                          if (entry.isActive) ...[
                            Expanded(
                              child: GrassBagPrimaryGlassButton(
                                label: '撤回至输入框',
                                icon: CupertinoIcons.arrow_uturn_left,
                                height: 36,
                                tier: tier,
                                insideGlass: true,
                                onTap: () {
                                  Navigator.of(context).pop();
                                  unawaited(ctrl.recallQueuedMessage(q.id));
                                  widget.onNavigateToChat?.call();
                                },
                              ),
                            ),
                            const SizedBox(width: 8),
                            GrassBagSecondaryGlassButton(
                              label: '移出',
                              height: 36,
                              padding: const EdgeInsets.symmetric(horizontal: 10),
                              tier: tier,
                              insideGlass: true,
                              destructive: true,
                              onTap: () => unawaited(ctrl.removeQueuedMessage(q.id)),
                            ),
                          ] else
                            Expanded(
                              child: GrassBagPrimaryGlassButton(
                                label: '切换到该对话处理',
                                icon: CupertinoIcons.arrow_right_circle,
                                height: 36,
                                tier: tier,
                                insideGlass: true,
                                onTap: () {
                                  Navigator.of(context).pop();
                                  ctrl.selectSession(entry.sessionId);
                                  widget.onNavigateToChat?.call();
                                },
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
          const SizedBox(height: 6),
        ],

        // 4. Unsent Offline / Failed Outbox Messages
        if (unsentItems.isNotEmpty) ...[
          sectionHeader('未发送消息', unsentItems.length, t.warn),
          for (final item in unsentItems) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: GrassBagFresnelGlassSurface(
                borderRadius: 16,
                innerWell: true,
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(CupertinoIcons.chat_bubble_text, size: 13, color: t.text3),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            item.sessionId.isEmpty
                                ? '新建对话'
                                : _sessionTitle(sessionTitles, item.sessionId),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.text2),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      item.text,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, height: 1.4, color: t.text),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      missing(item)
                          ? '暂未找到原对话，消息已保留。刷新会话列表后再恢复。'
                          : (item.errorMessage?.trim().isNotEmpty == true &&
                              item.errorMessage!.trim() != 'host_offline')
                          ? item.errorMessage!.trim()
                          : (connected
                              ? '已重连主机，可将此消息恢复到输入框确认后发送'
                              : '主机尚未连接，请先连接主机后再发送'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: t.text3),
                    ),
                    const SizedBox(height: 9),
                    Row(
                      children: [
                        Expanded(
                          child: connected
                              ? restoreButton(item)
                              : GrassBagPrimaryGlassButton(
                                  label: '连接主机',
                                  icon: CupertinoIcons.link,
                                  height: 36,
                                  tier: tier,
                                  insideGlass: true,
                                  onTap: () {
                                    final rootCtx = grassBagNavigatorKey.currentContext ??
                                        Navigator.of(context, rootNavigator: true).context;
                                    Navigator.of(context).pop();
                                    if (widget.onOpenHosts != null) {
                                      widget.onOpenHosts!();
                                    } else {
                                      scheduleMicrotask(() {
                                        if (rootCtx.mounted) {
                                          showHostQuickSheet(rootCtx, ref);
                                        }
                                      });
                                    }
                                  },
                                ),
                        ),
                        const SizedBox(width: 8),
                        GrassBagSecondaryGlassButton(
                          label: '复制',
                          height: 36,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          tier: tier,
                          insideGlass: true,
                          onTap: () {
                            Clipboard.setData(ClipboardData(text: item.text));
                            ctrl.showToast('已复制未发送草稿', tone: ToastTone.ok);
                          },
                        ),
                        const SizedBox(width: 8),
                        GrassBagSecondaryGlassButton(
                          label: '移除',
                          height: 36,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          tier: tier,
                          insideGlass: true,
                          destructive: true,
                          onTap: () async {
                            final ok = await showGrassBagConfirmDialog(
                              context,
                              title: '移除这条未发送消息？',
                              message: '移除后该条草稿将被永久删除，无法找回。',
                              confirmLabel: '确认移除',
                              isDestructive: true,
                            );
                            if (ok) ctrl.dismissOutboxEntry(item.id);
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ],
      ),
    );
  }
}
