import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/feature_state_widgets.dart';
import '../common/grassbag_sheets.dart';

class _JobListSig {
  const _JobListSig(this.jobs);
  final List<BackgroundJobRecord> jobs;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _JobListSig || other.jobs.length != jobs.length) return false;
    for (var i = 0; i < jobs.length; i++) {
      if (jobs[i].id != other.jobs[i].id || jobs[i].status != other.jobs[i].status) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => jobs.length;
}

class JobsPage extends ConsumerStatefulWidget {
  const JobsPage({super.key});

  @override
  ConsumerState<JobsPage> createState() => _JobsPageState();
}

class _JobsPageState extends ConsumerState<JobsPage> {
  final Set<String> _expandedIds = {};
  final Set<String> _collapsedIds = {};
  final Map<String, String?> _subscribedJobs = {};
  late final GrassBagController _ctrl;
  bool _initialLoading = false;

  @override
  void initState() {
    super.initState();
    _ctrl = ref.read(appProvider.notifier);
    if (ref.read(appProvider).jobs.isEmpty &&
        ref.read(appProvider).connectionPhase == ConnectionPhase.connected) {
      _initialLoading = true;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      try {
        await _ctrl.refreshJobs(silent: true);
      } finally {
        if (mounted && _initialLoading) setState(() => _initialLoading = false);
      }
      if (mounted) _reconcileRunningSubscriptions(ref.read(appProvider).jobs);
    });
  }

  @override
  void dispose() {
    for (final entry in _subscribedJobs.entries) {
      _ctrl.unsubscribeJobStream(entry.key, sessionId: entry.value);
    }
    _subscribedJobs.clear();
    super.dispose();
  }

  void _reconcileRunningSubscriptions(List<BackgroundJobRecord> jobs) {
    final running = jobs
        .where((j) => !GrassBagController.isTerminalJobStatus(j.status))
        .toList(growable: false);
    final runningIds = <String>{};
    for (final job in running) {
      runningIds.add(job.id);
      final isExp = _expandedIds.contains(job.id) ||
          (running.length == 1 && !_collapsedIds.contains(job.id));
      _syncJobSubscription(job, isExp);
    }
    final staleIds = _subscribedJobs.keys.where((id) => !runningIds.contains(id)).toList();
    for (final id in staleIds) {
      final sid = _subscribedJobs.remove(id);
      _ctrl.unsubscribeJobStream(id, sessionId: sid);
    }
  }

  void _syncJobSubscription(BackgroundJobRecord job, bool expanded) {
    if (expanded && !GrassBagController.isTerminalJobStatus(job.status)) {
      if (!_subscribedJobs.containsKey(job.id)) {
        final effSid = job.sessionId ?? ref.read(appProvider).activeSessionId ?? '';
        _subscribedJobs[job.id] = effSid;
        _ctrl.subscribeJobStream(job.id, sessionId: effSid);
      }
    } else if (_subscribedJobs.containsKey(job.id)) {
      final sid = _subscribedJobs.remove(job.id);
      _ctrl.unsubscribeJobStream(job.id, sessionId: sid);
    }
  }

  void _openLaunchSheet(BuildContext context, {String? initialCommand}) {
    if (!ref.read(appProvider).isDshConnected) {
      ref.read(appProvider.notifier).showToast('当前未连接主机，无法启动后台命令', tone: ToastTone.warn);
      return;
    }
    var hasDraft = (initialCommand?.trim().isNotEmpty ?? false);
    showGrassBagSheet<void>(
      context,
      title: '启动后台命令',
      subtitle: '在当前工作区后台执行并收集输出',
      onWillDismiss: () async {
        if (!hasDraft || !context.mounted) return true;
        return showGrassBagConfirmDialog(
          context,
          title: '放弃已输入的命令？',
          message: '关闭后已输入的内容将会丢失。',
          confirmLabel: '放弃',
          isDestructive: true,
        );
      },
      bodyBuilder: (sheetCtx) => _LaunchJobSheetBody(
        initialCommand: initialCommand,
        onDraftChanged: (dirty) => hasDraft = dirty,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<String>(
      appProvider.select((s) => '${s.activeHostId}:${s.activeSessionId}'),
      (prev, next) {
        if (prev != null && prev != next && mounted) {
          for (final entry in _subscribedJobs.entries) {
            _ctrl.unsubscribeJobStream(entry.key, sessionId: entry.value);
          }
          _subscribedJobs.clear();
          _expandedIds.clear();
          _collapsedIds.clear();
          unawaited(_ctrl.refreshJobs(silent: true));
        }
      },
    );
    ref.listen<ConnectionPhase>(appProvider.select((s) => s.connectionPhase), (prev, next) {
      if (prev != ConnectionPhase.connected && next == ConnectionPhase.connected && mounted) {
        // After a reconnect the underlying client changed, so clear stale subscription
        // tracking and re-subscribe all visible running jobs on the new connection.
        _subscribedJobs.clear();
        unawaited(_ctrl.refreshJobs(silent: true).then((_) {
          if (mounted) _reconcileRunningSubscriptions(ref.read(appProvider).jobs);
        }));
      }
    });
    ref.listen<List<BackgroundJobRecord>>(appProvider.select((s) => s.jobs), (prev, next) {
      if (mounted) _reconcileRunningSubscriptions(next);
    });
    // Watch ONLY job IDs & statuses via zero-allocation value equality so high-frequency
    // `outputLines` appends NEVER allocate strings or rebuild sibling job cards!
    ref.watch(
      appProvider.select(
        (s) => (
          jobSig: _JobListSig(s.jobs),
          glassTier: s.glassTier,
          connectionPhase: s.connectionPhase,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = MediaQuery.sizeOf(context).width >= 760;

    final running = state.jobs
        .where((j) => !GrassBagController.isTerminalJobStatus(j.status))
        .toList(growable: false);
    final finished = state.jobs
        .where((j) => GrassBagController.isTerminalJobStatus(j.status))
        .toList(growable: false);

    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, scrollProgress) => Stack(
            children: [
              Positioned.fill(
              child: Center(
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: isWide ? 720 : double.infinity),
                  child: RefreshIndicator.adaptive(
                    edgeOffset: topPad + 74,
                    onRefresh: () => ctrl.refreshJobs(
                      silent: state.connectionPhase == ConnectionPhase.connected,
                    ),
                    child: CustomScrollView(
                      physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
                      slivers: [
                        SliverPadding(
                          padding: EdgeInsets.fromLTRB(
                            16,
                            topPad + 76,
                            16,
                            state.jobs.isEmpty ? 0 : 40 + botPad,
                          ),
                          sliver: SliverMainAxisGroup(
                            slivers: [
                              if (state.connectionPhase != ConnectionPhase.connected)
                                SliverToBoxAdapter(
                                  child: Padding(
                                    padding: const EdgeInsets.only(bottom: 12),
                                    child: GrassBagStatusBanner(
                                      tone: GrassBagBannerTone.warn,
                                      icon: CupertinoIcons.wifi_exclamationmark,
                                      title: '未连接主机',
                                      message: '恢复连接后自动同步后台任务与日志。',
                                      borderRadius: 18,
                                      padding: const EdgeInsets.all(12),
                                      trailing: GrassBagSecondaryGlassButton(
                                        label: '重试连接',
                                        height: 30,
                                        padding: const EdgeInsets.symmetric(horizontal: 10),
                                        tier: state.glassTier,
                                        insideGlass: true,
                                        accentForeground: true,
                                        onTap: () => unawaited(ctrl.probeAndRefreshHost(state.activeHostId)),
                                      ),
                                    ),
                                  ),
                                ),
                              if (running.isNotEmpty) ...[
                                SliverToBoxAdapter(
                                  child: Padding(
                                    padding: const EdgeInsets.only(bottom: 8),
                                    child: _SectionLabel('运行中 (${running.length})'),
                                  ),
                                ),
                                SliverList.builder(
                                  itemCount: running.length,
                                  itemBuilder: (_, idx) {
                                    final job = running[idx];
                                    final isExp = _expandedIds.contains(job.id) ||
                                        (running.length == 1 && !_collapsedIds.contains(job.id));
                                    return Padding(
                                      padding: const EdgeInsets.only(bottom: 12),
                                      child: _IsolatedJobCard(
                                        key: ValueKey('job-${job.id}'),
                                        jobId: job.id,
                                        expanded: isExp,
                                        onToggle: () {
                                          final nextExp = !isExp;
                                          setState(() {
                                            if (nextExp) {
                                              _expandedIds.add(job.id);
                                              _collapsedIds.remove(job.id);
                                            } else {
                                              _expandedIds.remove(job.id);
                                              _collapsedIds.add(job.id);
                                            }
                                          });
                                          _syncJobSubscription(job, nextExp);
                                        },
                                        onKill: (liveJob) async {
                                          final ok = await showGrassBagConfirmDialog(
                                            context,
                                            title: '终止后台任务',
                                            message: '确定强制终止「${liveJob.command}」吗？',
                                            confirmLabel: '确认终止',
                                            isDestructive: true,
                                          );
                                          if (ok) {
                                            unawaited(ctrl.killJob(liveJob.id));
                                          }
                                        },
                                      ),
                                    );
                                  },
                                ),
                              ],
                              if (finished.isNotEmpty) ...[
                                SliverToBoxAdapter(
                                  child: Padding(
                                    padding: const EdgeInsets.only(top: 4, bottom: 8),
                                    child: Row(
                                      children: [
                                        Expanded(
                                          child: _SectionLabel('已完成 / 已终止 (${finished.length})'),
                                        ),
                                        GrassBagSpringTap(
                                          pressedScale: 0.94,
                                          enablePointerGlow: false,
                                          haptic: true,
                                          onTap: ctrl.clearFinishedJobs,
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                            child: Text(
                                              '清理已结束',
                                              style: TextStyle(
                                                fontSize: 12,
                                                fontWeight: FontWeight.w600,
                                                color: t.primary,
                                              ),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                SliverList.builder(
                                  itemCount: finished.length,
                                  itemBuilder: (_, idx) {
                                    final job = finished[idx];
                                    return Padding(
                                      padding: const EdgeInsets.only(bottom: 12),
                                      child: _IsolatedJobCard(
                                        key: ValueKey('job-${job.id}'),
                                        jobId: job.id,
                                        expanded: _expandedIds.contains(job.id),
                                        onToggle: () => setState(() {
                                          if (!_expandedIds.add(job.id)) _expandedIds.remove(job.id);
                                        }),
                                        onKill: null,
                                        onRerun: (liveJob) async {
                                          if (!state.isDshConnected) {
                                            ctrl.showToast('当前未连接主机，无法重新运行命令', tone: ToastTone.warn);
                                            return;
                                          }
                                          final err = await ctrl.launchQuickJob(liveJob.command);
                                          if (err != null && context.mounted) {
                                            _openLaunchSheet(context, initialCommand: liveJob.command);
                                          }
                                        },
                                      ),
                                    );
                                  },
                                ),
                              ],
                            ],
                          ),
                        ),
                        if (state.jobs.isEmpty && _initialLoading)
                          SliverFillRemaining(
                            hasScrollBody: false,
                            child: Padding(
                              padding: EdgeInsets.only(bottom: 40 + botPad),
                              child: const Align(
                                alignment: Alignment(0, -0.34),
                                child: _JobsLoadingCapsule(),
                              ),
                            ),
                          )
                        else if (state.jobs.isEmpty)
                          SliverFillRemaining(
                            hasScrollBody: false,
                            child: Padding(
                              padding: EdgeInsets.only(bottom: 40 + botPad),
                              child: Align(
                                alignment: const Alignment(0, -0.34),
                                child: GrassBagFeatureEmptyCard(
                                  icon: CupertinoIcons.bolt_horizontal_circle,
                                  title: '暂无后台任务',
                                  subtitle: '监听日志、运行开发服务或长耗时任务',
                                  actionLabel: '启动一条后台命令',
                                  actionIcon: CupertinoIcons.play_fill,
                                  primaryAction: true,
                                  onAction: () => _openLaunchSheet(context),
                                  secondaryActionLabel: '刷新任务',
                                  secondaryActionIcon: CupertinoIcons.refresh,
                                  onSecondaryAction: () => unawaited(ctrl.refreshJobs()),
                                  tier: state.glassTier,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: GrassBagUnifiedHeader(
                title: '后台任务',
                subtitle: '${running.length} 项运行中',
                tier: state.glassTier,
                scrollProgressListenable: scrollProgress,
                onBack: () => Navigator.of(context).pop(),
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    GrassBagGlassCircleButton(
                      icon: CupertinoIcons.refresh,
                      tooltip: '刷新后台任务',
                      tier: state.glassTier,
                      useOwnLayer: false,
                      onTap: () => unawaited(ctrl.refreshJobs()),
                    ),
                    const SizedBox(width: 8),
                    GrassBagGlassCircleButton(
                      icon: CupertinoIcons.add,
                      tooltip: '启动后台命令',
                      tier: state.glassTier,
                      useOwnLayer: false,
                      onTap: () => _openLaunchSheet(context),
                    ),
                  ],
                ),
              ),
            ),
            const GrassBagToastOverlay(bottomOffset: 28),
          ],
        ),
        ),
      ),
    );
  }
}

class _JobsLoadingCapsule extends StatelessWidget {
  const _JobsLoadingCapsule();

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isFrosted = ambientTier == GrassBagGlassTier.frosted;
    final fill = isSolid
        ? t.cardSolid
        : (t.isDark
            ? Color.lerp(t.cardSolid, Colors.white, 0.05)!
                .withValues(alpha: isFrosted ? 0.82 : 0.70)
            : Colors.white.withValues(alpha: isFrosted ? 0.86 : 0.78));

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 28),
      child: Center(
        child: GrassBagFresnelGlassSurface(
          isPill: true,
          elevated: false,
          paintTopSheen: false,
          tintColor: fill,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(
                width: 26,
                height: 26,
                child: OverflowBox(
                  alignment: Alignment.center,
                  minWidth: 26,
                  maxWidth: 26,
                  minHeight: 84,
                  maxHeight: 84,
                  child: GrassBagFeatureSkeletonList(
                    preset: GrassBagFeatureSkeletonPreset.job,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              ExcludeSemantics(
                child: Text(
                  '正在加载后台任务…',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w500,
                    letterSpacing: -0.15,
                    color: t.text2,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Lightweight flat superellipse/stadium recessed inner well for nesting inside
/// [GrassBagCard] or floating sheets without double Fresnel rims, wireframe
/// double borders, or plastic top sheen across Liquid, Frosted, and Solid tiers.
class _JobInnerWell extends StatelessWidget {
  const _JobInnerWell({
    required this.child,
    this.borderRadius = 12,
    this.isPill = false,
    this.padding,
    this.tintColor,
  });

  final Widget child;
  final double borderRadius;
  final bool isPill;
  final EdgeInsetsGeometry? padding;
  final Color? tintColor;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isFrosted = ambientTier == GrassBagGlassTier.frosted;

    final Color bg;
    if (isSolid) {
      final baseUntinted = t.isDark
          ? Color.lerp(t.cardSolid, Colors.white, 0.085)!
          : const Color(0xFFF0F4F8);
      bg = tintColor != null ? Color.alphaBlend(tintColor!, t.cardSolid) : baseUntinted;
    } else {
      bg = tintColor ??
          (t.isDark
              ? Colors.white.withValues(alpha: isFrosted ? 0.095 : 0.078)
              : const Color(0x0D122436));
    }

    final side = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : BorderSide.none;
    final ShapeBorder shape = isPill
        ? StadiumBorder(side: side)
        : RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(borderRadius),
            side: side,
          );

    final Widget body = padding != null
        ? Padding(padding: padding!, child: child)
        : child;

    return DecoratedBox(
      decoration: ShapeDecoration(color: bg, shape: shape),
      child: body,
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(left: 12),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          letterSpacing: 0.1,
          color: t.text3,
        ),
      ),
    );
  }
}

class _IsolatedJobCard extends ConsumerWidget {
  const _IsolatedJobCard({
    super.key,
    required this.jobId,
    required this.expanded,
    required this.onToggle,
    required this.onKill,
    this.onRerun,
  });

  final String jobId;
  final bool expanded;
  final VoidCallback onToggle;
  final Future<void> Function(BackgroundJobRecord job)? onKill;
  final Future<void> Function(BackgroundJobRecord job)? onRerun;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final job = ref.watch(
      appProvider.select(
        (s) => s.jobs.where((j) => j.id == jobId).firstOrNull,
      ),
    );
    if (job == null) return const SizedBox.shrink();
    return RepaintBoundary(
      child: _JobCard(
        job: job,
        expanded: expanded,
        onToggle: onToggle,
        onKill: onKill == null ? null : () => onKill!(job),
        onRerun: onRerun == null ? null : () => onRerun!(job),
      ),
    );
  }
}

class _JobCard extends StatelessWidget {
  const _JobCard({
    required this.job,
    required this.expanded,
    required this.onToggle,
    required this.onKill,
    this.onRerun,
  });

  final BackgroundJobRecord job;
  final bool expanded;
  final VoidCallback onToggle;
  final VoidCallback? onKill;
  final VoidCallback? onRerun;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final st = job.status.toLowerCase();
    final isRunning = st == 'running';
    final isFailed = st == 'failed' || st == 'error';
    final isKilled = st == 'killed' || st == 'cancelled' || st == 'terminated';
    final badgeColor = isRunning
        ? t.ok
        : (isFailed || isKilled ? t.err : t.text3);
    final badgeLabel = isRunning
        ? '运行中'
        : (isFailed ? '失败' : (isKilled ? '已终止' : '已完成'));
    final metaLine = [
      if (job.cwd.isNotEmpty) job.cwd,
      if (job.startedAtLabel.isNotEmpty) job.startedAtLabel,
    ].join(' · ');

    return GrassBagCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              GrassBagSquircleIcon(
                icon: isRunning
                    ? CupertinoIcons.waveform_path_ecg
                    : (isFailed || isKilled
                        ? CupertinoIcons.exclamationmark_triangle_fill
                        : CupertinoIcons.checkmark_alt),
                color: badgeColor,
                size: 34,
                iconSize: 16,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      job.command,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontFamily: 'monospace',
                        fontWeight: FontWeight.w600,
                        color: t.text,
                      ),
                    ),
                    if (metaLine.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        metaLine,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: t.text3),
                      ),
                    ],
                  ],
                ),
              ),
              GrassBagFeatureStatusPill(
                label: badgeLabel,
                tone: isRunning
                    ? GrassBagFeatureStatusTone.success
                    : (isFailed || isKilled
                        ? GrassBagFeatureStatusTone.danger
                        : GrassBagFeatureStatusTone.neutral),
                showDot: isRunning,
                pulsing: isRunning,
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              GrassBagSpringTap(
                onTap: onToggle,
                enablePointerGlow: false,
                haptic: true,
                child: _JobInnerWell(
                  isPill: true,
                  padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 5),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        expanded ? CupertinoIcons.chevron_up : CupertinoIcons.chevron_down,
                        size: 12,
                        color: t.text2,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        expanded
                            ? '收起日志'
                            : (isRunning
                                ? '实时输出 (${job.outputLines.length} 行)'
                                : '查看日志 (${job.outputLines.length} 行)'),
                        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.text2),
                      ),
                    ],
                  ),
                ),
              ),
              if ((expanded || isFailed || isKilled) && job.outputLines.isNotEmpty)
                GrassBagSpringTap(
                  enablePointerGlow: false,
                  haptic: true,
                  onTap: () {
                    final start = job.outputLines.length > 40 ? job.outputLines.length - 40 : 0;
                    final tail = job.outputLines.sublist(start).join('\n').trim();
                    final snippet = '```text\n\$ ${job.command}\n$tail\n```';
                    ProviderScope.containerOf(context, listen: false)
                        .read(appProvider.notifier)
                        .insertComposerQuote(
                          snippet,
                          sourceLabel: job.command,
                        );
                    GrassBagHaptics.selection();
                    if (Navigator.of(context).canPop()) {
                      Navigator.of(context).popUntil((r) => r.isFirst);
                    }
                  },
                  child: _JobInnerWell(
                    isPill: true,
                    tintColor: (isFailed || isKilled) ? t.errSoft : t.primarySoft,
                    padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          CupertinoIcons.quote_bubble,
                          size: 11.5,
                          color: (isFailed || isKilled) ? t.err : t.primary,
                        ),
                        const SizedBox(width: 4),
                        Text(
                          (isFailed || isKilled) ? '引用日志排查' : '引用到对话',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: (isFailed || isKilled) ? t.err : t.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              if (expanded && job.outputLines.isNotEmpty)
                GrassBagSpringTap(
                  enablePointerGlow: false,
                  haptic: true,
                  onTap: () {
                    Clipboard.setData(ClipboardData(text: job.outputLines.join('\n')));
                    ProviderScope.containerOf(context, listen: false)
                        .read(appProvider.notifier)
                        .showToast('已复制任务日志到剪贴板', tone: ToastTone.ok);
                  },
                  child: _JobInnerWell(
                    isPill: true,
                    tintColor: t.primarySoft,
                    padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.doc_on_doc, size: 11.5, color: t.primary),
                        const SizedBox(width: 4),
                        Text(
                          '复制日志',
                          style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.primary),
                        ),
                      ],
                    ),
                  ),
                ),
              if (onRerun != null)
                GrassBagSpringTap(
                  onTap: onRerun!,
                  enablePointerGlow: false,
                  haptic: true,
                  child: _JobInnerWell(
                    isPill: true,
                    tintColor: t.primarySoft,
                    padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.arrow_clockwise, size: 11.5, color: t.primary),
                        const SizedBox(width: 4),
                        Text(
                          '重新运行',
                          style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.primary),
                        ),
                      ],
                    ),
                  ),
                ),
              if (onKill != null)
                GrassBagSpringTap(
                  onTap: onKill!,
                  enablePointerGlow: false,
                  haptic: true,
                  child: _JobInnerWell(
                    isPill: true,
                    tintColor: t.errSoft,
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.stop_fill, size: 11, color: t.err),
                        const SizedBox(width: 4),
                        Text(
                          '终止进程',
                          style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.err),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
          GrassBagSmoothDisclosure(
            expanded: expanded,
            child: Padding(
              padding: const EdgeInsets.only(top: 10),
              child: _JobLogConsole(lines: job.outputLines, running: isRunning),
            ),
          ),
        ],
      ),
    );
  }
}

class _JobLogConsole extends StatefulWidget {
  const _JobLogConsole({required this.lines, this.running = true});
  final List<String> lines;
  final bool running;

  @override
  State<_JobLogConsole> createState() => _JobLogConsoleState();
}

class _JobLogConsoleState extends State<_JobLogConsole> {
  final ScrollController _ctrl = ScrollController();
  bool _scrolledUp = false;
  bool _programmaticJump = false;
  double _lastObservedPixels = 0.0;

  @override
  void initState() {
    super.initState();
    _ctrl.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToTailIfNearBottom(force: true));
  }

  void _onScroll() {
    if (!mounted || !_ctrl.hasClients || _programmaticJump) return;
    final pos = _ctrl.position;
    if ((pos.pixels - _lastObservedPixels).abs() < 0.5) return;
    _lastObservedPixels = pos.pixels;
    final away = (pos.maxScrollExtent - pos.pixels) > 56.0;
    if (away != _scrolledUp) setState(() => _scrolledUp = away);
  }

  @override
  void didUpdateWidget(covariant _JobLogConsole oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.lines, widget.lines)) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToTailIfNearBottom(force: false));
    }
  }

  void _jumpToTailIfNearBottom({required bool force}) {
    if (!mounted || !_ctrl.hasClients) return;
    final pos = _ctrl.position;
    if (force || !_scrolledUp) {
      _programmaticJump = true;
      try {
        _ctrl.jumpTo(pos.maxScrollExtent);
        _lastObservedPixels = _ctrl.position.pixels;
      } finally {
        _programmaticJump = false;
      }
      if (_scrolledUp) setState(() => _scrolledUp = false);
    }
  }

  @override
  void dispose() {
    _ctrl.removeListener(_onScroll);
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    const maxTailLines = 500;
    final total = widget.lines.length;
    final tailOffset = total > maxTailLines ? total - maxTailLines : 0;
    final visibleCount = total - tailOffset;
    final minRunningHeight = widget.running ? 168.0 : 64.0;
    final viewportHeight = visibleCount == 0
        ? (widget.running ? 112.0 : 44.0)
        : (visibleCount * 17.5 + 24.0 + (tailOffset > 0 ? 22.0 : 0.0))
            .clamp(minRunningHeight, 260.0);
    final logTier = resolveAmbientGlassTier(context);
    final logSolid = logTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final logBg = logSolid
        ? Color.alphaBlend(t.codeBg, t.cardSolid)
        : t.codeBg;
    return ClipRSuperellipse(
      borderRadius: BorderRadius.circular(14),
      child: AnimatedContainer(
        duration: GrassBagMotion.duration(context, const Duration(milliseconds: 140)),
        curve: Curves.easeOutCubic,
        width: double.infinity,
        height: viewportHeight,
        padding: const EdgeInsets.all(11),
        decoration: ShapeDecoration(
          color: logBg,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(14),
            side: highContrast
                ? BorderSide(color: t.sepStrong, width: 1.0)
                : BorderSide.none,
          ),
        ),
        child: visibleCount == 0
            ? Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  widget.running ? '（等待输出…）' : '（该任务无标准输出）',
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.48,
                    fontFamily: 'monospace',
                    color: t.text3,
                  ),
                ),
              )
            : Stack(
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (tailOffset > 0)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: Text(
                            '… 已省略早期 $tailOffset 行，仅展示最新 $maxTailLines 行（复制可获取完整日志）',
                            style: TextStyle(
                              fontSize: 10.5,
                              color: t.text3,
                            ),
                          ),
                        ),
                      Expanded(
                        child: RepaintBoundary(
                          child: SelectionArea(
                            contextMenuBuilder: buildGrassBagSelectableContextMenu,
                            child: ListView.builder(
                              controller: _ctrl,
                              addAutomaticKeepAlives: false,
                              itemCount: visibleCount,
                              itemBuilder: (_, idx) => Text(
                                widget.lines[tailOffset + idx],
                                style: TextStyle(
                                  fontSize: 11.5,
                                  height: 1.48,
                                  fontFamily: 'monospace',
                                  color: t.codeFg,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  Positioned(
                    right: 2,
                    bottom: 2,
                    child: AnimatedScale(
                      scale: _scrolledUp ? 1.0 : 0.85,
                      duration: GrassBagMotion.duration(context, const Duration(milliseconds: 170)),
                      curve: Curves.easeOutCubic,
                      child: AnimatedOpacity(
                        opacity: _scrolledUp ? 1.0 : 0.0,
                        duration: GrassBagMotion.duration(context, const Duration(milliseconds: 160)),
                        child: IgnorePointer(
                          ignoring: !_scrolledUp,
                          child: GrassBagPrimaryGlassButton(
                            label: '最新输出',
                            icon: CupertinoIcons.arrow_down,
                            height: 36,
                            padding: const EdgeInsets.symmetric(horizontal: 11),
                            tier: logTier,
                            insideGlass: true,
                            onTap: () {
                              if (!_ctrl.hasClients) return;
                              if (MediaQuery.disableAnimationsOf(context)) {
                                _jumpToTailIfNearBottom(force: true);
                              } else {
                                if (_scrolledUp) setState(() => _scrolledUp = false);
                                _ctrl.animateTo(
                                  _ctrl.position.maxScrollExtent,
                                  duration: const Duration(milliseconds: 220),
                                  curve: Curves.easeOutCubic,
                                );
                              }
                            },
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

class _LaunchJobSheetBody extends ConsumerStatefulWidget {
  const _LaunchJobSheetBody({this.initialCommand, this.onDraftChanged});
  final String? initialCommand;
  final ValueChanged<bool>? onDraftChanged;

  @override
  ConsumerState<_LaunchJobSheetBody> createState() => _LaunchJobSheetBodyState();
}

class _LaunchJobSheetBodyState extends ConsumerState<_LaunchJobSheetBody> {
  static const _quickCmds = <(String, String)>[
    ('持续运行测试', 'npm run test -- --watch'),
    ('代码静态检查', 'flutter analyze'),
    ('查看 Git 状态', 'git status -sb'),
    ('跟踪服务日志', 'tail -f logs/server.log'),
  ];

  late final TextEditingController _cmdCtrl =
      TextEditingController(text: widget.initialCommand ?? '');
  String? _err;
  bool _submitting = false;

  void _syncDraft() {
    widget.onDraftChanged?.call(_cmdCtrl.text.trim().isNotEmpty);
  }

  @override
  void dispose() {
    _cmdCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final text = _cmdCtrl.text.trim();
    if (text.isEmpty) {
      setState(() => _err = '请输入要在后台运行的命令');
      return;
    }
    if (ref.read(appProvider).connectionPhase != ConnectionPhase.connected) {
      setState(() => _err = '当前未连接主机，请先恢复连接后再启动');
      return;
    }
    setState(() {
      _submitting = true;
      _err = null;
    });
    try {
      final err = await ref.read(appProvider.notifier).launchQuickJob(text);
      if (!mounted) return;
      if (err == null) {
        widget.onDraftChanged?.call(false);
        Navigator.of(context).pop();
      } else {
        setState(() => _err = err);
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final watched = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          activeWorkspace: s.activeWorkspace,
          activeWorkspaceDisplayName: s.activeWorkspaceDisplayName,
          workspaces: s.workspaces,
        ),
      ),
    );
    final tier = watched.glassTier;
    final matchedWs = watched.workspaces
        .where((w) => w.id == watched.activeWorkspace || w.path == watched.activeWorkspace || w.name == watched.activeWorkspace)
        .firstOrNull;
    final displayCwd = matchedWs?.path.isNotEmpty == true
        ? matchedWs!.path
        : (watched.activeWorkspaceDisplayName.isNotEmpty
            ? watched.activeWorkspaceDisplayName
            : '默认工作目录');
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _JobInnerWell(
          borderRadius: 12,
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 7),
          child: Row(
            children: [
              Icon(CupertinoIcons.folder, size: 13, color: t.text3),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '执行目录：$displayCwd',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: t.text2),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        GrassBagTextField(
          controller: _cmdCtrl,
          autofocus: true,
          insideGlass: true,
          monospace: true,
          textInputAction: TextInputAction.done,
          hasError: _err != null,
          onChanged: (_) {
            _syncDraft();
            if (_err != null) setState(() => _err = null);
          },
          onSubmitted: (_) => _submit(),
          placeholder: '输入要在后台运行的命令行…',
          fontSize: 13.5,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        ),
        if (_err != null) ...[
          const SizedBox(height: 6),
          Text(_err!, style: TextStyle(fontSize: 12, color: t.err)),
        ],
        const SizedBox(height: 10),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final pair in _quickCmds)
              GrassBagSpringTap(
                enablePointerGlow: false,
                haptic: true,
                onTap: () {
                  _cmdCtrl.text = pair.$2;
                  _syncDraft();
                  if (_err != null) setState(() => _err = null);
                },
                child: _JobInnerWell(
                  isPill: true,
                  padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 6),
                  child: Text(
                    '${pair.$1} · ${pair.$2}',
                    style: TextStyle(fontSize: 11.5, color: t.text2),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '取消',
                tier: tier,
                insideGlass: true,
                enabled: !_submitting,
                onTap: _submitting ? null : () => unawaited(Navigator.of(context).maybePop()),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: _submitting ? '正在启动…' : '后台启动',
                tier: tier,
                insideGlass: true,
                enabled: !_submitting,
                onTap: _submitting ? null : _submit,
              ),
            ),
          ],
        ),
      ],
    );
  }
}
