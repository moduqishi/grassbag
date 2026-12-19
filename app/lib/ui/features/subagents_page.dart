import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/feature_state_widgets.dart';
import '../common/grassbag_sheets.dart';
import 'subagent_topology_tree.dart';

class SubagentsPage extends ConsumerStatefulWidget {
  const SubagentsPage({
    super.key,
    this.initialViewMode = SubagentViewMode.topology,
    this.parentIdBySubagentId = const {},
  });

  final SubagentViewMode initialViewMode;
  final Map<String, String?> parentIdBySubagentId;

  @override
  ConsumerState<SubagentsPage> createState() => _SubagentsPageState();
}

class _SubagentsPageState extends ConsumerState<SubagentsPage> {
  bool _initialLoading = false;
  late SubagentViewMode _viewMode;

  @override
  void initState() {
    super.initState();
    _viewMode = widget.initialViewMode;
    final initState = ref.read(appProvider);
    if (initState.subagents.isEmpty &&
        initState.connectionPhase == ConnectionPhase.connected) {
      _initialLoading = true;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      try {
        await ref.read(appProvider.notifier).refreshSubagentsOnly(silent: true);
      } finally {
        if (mounted && _initialLoading) setState(() => _initialLoading = false);
      }
    });
  }

  void _openPromptSheet(BuildContext context, SubagentItem sub) {
    final current = ref.read(appProvider);
    if (!current.kernel.capabilities.subagentStreams) {
      ref.read(appProvider.notifier).showToast(
            '当前内核未启用子代理实时交互能力',
            tone: ToastTone.warn,
          );
      return;
    }
    if (!current.isDshConnected) {
      ref.read(appProvider.notifier).showToast(
            '当前未连接主机，请先恢复连接后再发送补充指令',
            tone: ToastTone.warn,
          );
      return;
    }
    var hasDraft = false;
    showGrassBagSheet<void>(
      context,
      title: '向 ${sub.name} 发送补充指令',
      subtitle: '${sub.role} · ${sub.model}',
      onWillDismiss: () async {
        if (!hasDraft || !context.mounted) return true;
        return showGrassBagConfirmDialog(
          context,
          title: '放弃已输入的补充指令？',
          message: '关闭后当前未发送的指令内容将不会保留。',
          confirmLabel: '放弃并关闭',
          isDestructive: true,
        );
      },
      bodyBuilder: (sheetCtx) => _SubagentPromptDialogBody(
        sub: sub,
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
          unawaited(ref.read(appProvider.notifier).refreshSubagentsOnly(silent: true));
        }
      },
    );
    ref.listen<ConnectionPhase>(
      appProvider.select((s) => s.connectionPhase),
      (prev, next) {
        if (prev != ConnectionPhase.connected && next == ConnectionPhase.connected && mounted) {
          unawaited(ref.read(appProvider.notifier).refreshSubagentsOnly(silent: true));
        }
      },
    );
    ref.watch(
      appProvider.select(
        (s) => (
          subagents: s.subagents,
          glassTier: s.glassTier,
          connectionPhase: s.connectionPhase,
          sessionBranches: s.sessionBranches,
          activeSessionId: s.activeSessionId,
          supportsSubagentStreams: s.kernel.capabilities.subagentStreams,
          kernelShortName: s.kernel.descriptor.effectiveShortName,
          modelName: s.modelName,
        ),
      ),
    );
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = MediaQuery.sizeOf(context).width >= 760;

    final supportsSubagentStreams = state.kernel.capabilities.subagentStreams;
    final kernelShortName = state.kernel.descriptor.effectiveShortName;
    final telemetrySummary = SubagentTelemetrySummary.fromItems(state.subagents);
    final runningCount = telemetrySummary.running;

    String? activeSessionTitle;
    if (state.activeSessionId != null) {
      for (final s in state.sessions) {
        if (s.id == state.activeSessionId && s.title.trim().isNotEmpty) {
          activeSessionTitle = s.title.trim();
          break;
        }
      }
    }
    activeSessionTitle ??=
        (state.parentSessionTitle != null && state.parentSessionTitle!.trim().isNotEmpty)
            ? state.parentSessionTitle!.trim()
            : null;

    Future<void> handleInterrupt(SubagentItem sub) async {
      final ok = await showGrassBagConfirmDialog(
        context,
        title: '中断子代理「${sub.name}」？',
        message: '确定强制中断该正在执行的子代理任务吗？',
        confirmLabel: '确认中断',
        isDestructive: true,
      );
      if (ok) ctrl.interruptSubagent(sub.id);
    }

    void handlePrompt(SubagentItem sub) {
      if (!supportsSubagentStreams) return;
      if (!state.isDshConnected) {
        ctrl.showToast(
          '当前未连接主机，无法向子代理发送补充指令',
          tone: ToastTone.warn,
        );
        return;
      }
      _openPromptSheet(context, sub);
    }

    void handleInspect(SubagentItem sub) {
      Navigator.of(context).popUntil((route) => route.isFirst);
      ctrl.openSubagentSession(
        sub.id,
        childTitle: sub.name,
        worktree: sub.worktreeBranch,
      );
    }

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
                    onRefresh: () => ctrl.refreshSubagentsOnly(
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
                            state.subagents.isEmpty ? 0 : 40 + botPad,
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
                                      message: '恢复连接后自动同步子代理任务。',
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
                              if (state.subagents.isNotEmpty)
                                SliverToBoxAdapter(
                                  child: Padding(
                                    padding: const EdgeInsets.only(bottom: 12),
                                    child: SubagentTelemetryBar(
                                      summary: telemetrySummary,
                                      mode: _viewMode,
                                      supportsStreams: supportsSubagentStreams,
                                      kernelDisplayName: kernelShortName,
                                      onModeChanged: (next) {
                                        if (_viewMode != next) {
                                          setState(() => _viewMode = next);
                                        }
                                      },
                                    ),
                                  ),
                                ),
                              if (state.subagents.isNotEmpty &&
                                  _viewMode == SubagentViewMode.topology)
                                SliverToBoxAdapter(
                                  child: SubagentTopologyTree(
                                    items: state.subagents,
                                    supportsStreams: supportsSubagentStreams,
                                    parentIdBySubagentId: widget.parentIdBySubagentId,
                                    sessionBranches: state.sessionBranches,
                                    rootSessionId: state.activeSessionId,
                                    rootAgentTitle: activeSessionTitle,
                                    rootAgentModel: state.modelName,
                                    isConnected: state.isDshConnected,
                                    onPrompt: handlePrompt,
                                    onInterrupt: handleInterrupt,
                                    onInspect: handleInspect,
                                  ),
                                ),
                              if (state.subagents.isNotEmpty &&
                                  _viewMode == SubagentViewMode.list)
                                SliverList.builder(
                                  itemCount: state.subagents.length,
                                  itemBuilder: (_, idx) {
                                    final sub = state.subagents[idx];
                                    final stKind = classifySubagentStatus(sub.status);
                                    final canPrompt = supportsSubagentStreams &&
                                        (stKind == SubagentNodeStatusKind.running ||
                                            stKind == SubagentNodeStatusKind.waiting);
                                    final canInterrupt = supportsSubagentStreams &&
                                        state.isDshConnected &&
                                        stKind == SubagentNodeStatusKind.running;
                                    return Padding(
                                      padding: const EdgeInsets.only(bottom: 12),
                                      child: RepaintBoundary(
                                        child: SubagentLineageCard(
                                          item: sub,
                                          onPrompt: canPrompt ? () => handlePrompt(sub) : null,
                                          onInterrupt:
                                              canInterrupt ? () => unawaited(handleInterrupt(sub)) : null,
                                          onInspect: sub.id.trim().isNotEmpty
                                              ? () => handleInspect(sub)
                                              : null,
                                        ),
                                      ),
                                    );
                                  },
                                ),
                            ],
                          ),
                        ),
                        if (state.subagents.isEmpty && _initialLoading)
                          SliverFillRemaining(
                            hasScrollBody: false,
                            child: Padding(
                              padding: EdgeInsets.only(bottom: 40 + botPad),
                              child: const Align(
                                alignment: Alignment(0, -0.34),
                                child: GrassBagFeatureSkeletonList(
                                  preset: GrassBagFeatureSkeletonPreset.subagent,
                                ),
                              ),
                            ),
                          )
                        else if (state.subagents.isEmpty)
                          SliverFillRemaining(
                            hasScrollBody: false,
                            child: Padding(
                              padding: EdgeInsets.only(bottom: 40 + botPad),
                              child: Align(
                                alignment: const Alignment(0, -0.34),
                                child: GrassBagFeatureEmptyCard(
                                  icon: CupertinoIcons.arrow_branch,
                                  title: '暂无协作子代理',
                                  subtitle: '复杂调研、重构或审查时，助手可派出多个子代理并行处理。',
                                  actionLabel: '去对话试试多代理协作',
                                  actionIcon: CupertinoIcons.paperplane_fill,
                                  primaryAction: true,
                                  onAction: () {
                                    ctrl.prefillComposerPrompt(
                                      '/teamwork 并行分析项目结构、找出关键问题并整理优化方案',
                                    );
                                    if (Navigator.of(context).canPop()) {
                                      Navigator.of(context).popUntil((r) => r.isFirst);
                                    }
                                  },
                                  secondaryActionLabel: '刷新状态',
                                  secondaryActionIcon: CupertinoIcons.refresh,
                                  onSecondaryAction: () => unawaited(ctrl.refreshSubagentsOnly()),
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
                title: '协作子代理',
                subtitle: runningCount > 0 ? '$runningCount 个运行中' : '${state.subagents.length} 条协作任务',
                tier: state.glassTier,
                scrollProgressListenable: scrollProgress,
                onBack: () => Navigator.of(context).pop(),
                trailing: GrassBagGlassCircleButton(
                  icon: CupertinoIcons.refresh,
                  tooltip: '刷新子代理状态',
                  tier: state.glassTier,
                  useOwnLayer: false,
                  onTap: () => unawaited(ctrl.refreshSubagentsOnly()),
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

/// Reusable card also embedded in Session Detail Workbench's「子代理」tab.
class SubagentLineageCard extends StatelessWidget {
  const SubagentLineageCard({
    super.key,
    required this.item,
    required this.onPrompt,
    required this.onInterrupt,
    this.onInspect,
  });

  final SubagentItem item;
  final VoidCallback? onPrompt;
  final VoidCallback? onInterrupt;
  final VoidCallback? onInspect;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final st = item.status.toLowerCase();
    final isRunning = st == 'running';
    final isPending = st == 'pending' || st == 'queued' || st == 'waiting';
    final isFailed = st == 'failed' || st == 'error';
    final isInterrupted = st == 'interrupted' || st == 'cancelled' || st == 'canceled';
    final statusColor = isRunning
        ? t.primary
        : (isPending
            ? t.warn
            : (isFailed ? t.err : (isInterrupted ? t.warn : t.ok)));
    final statusLabel = isRunning
        ? '执行中'
        : (isPending
            ? '排队中'
            : (isFailed ? '失败' : (isInterrupted ? '已中断' : '已完成')));
    final roleLabel = item.role.trim().toLowerCase() == 'subagent' ? '协作子代理' : item.role.trim();
    final metaLine = [
      if (roleLabel.isNotEmpty) roleLabel,
      if (item.model.isNotEmpty) item.model,
      if (item.durationLabel.isNotEmpty) item.durationLabel,
    ].join(' · ');

    return GrassBagCard(
      padding: const EdgeInsets.all(15),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              GrassBagSquircleIcon(
                icon: CupertinoIcons.arrow_branch,
                color: statusColor,
                size: 36,
                iconSize: 17,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            item.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.2,
                              color: t.text,
                            ),
                          ),
                        ),
                        const SizedBox(width: 7),
                        GrassBagFeatureStatusPill(
                          label: statusLabel,
                          tone: isRunning
                              ? GrassBagFeatureStatusTone.primary
                              : (isPending || isInterrupted
                                  ? GrassBagFeatureStatusTone.warning
                                  : (isFailed
                                      ? GrassBagFeatureStatusTone.danger
                                      : GrassBagFeatureStatusTone.success)),
                          showDot: isRunning || isPending,
                          pulsing: isRunning || isPending,
                          compact: true,
                        ),
                      ],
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
            ],
          ),
          if (item.taskSummary.trim().isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              item.taskSummary,
              style: TextStyle(fontSize: 13.5, height: 1.42, color: t.text),
            ),
          ],
          if (item.worktreeBranch != null && item.worktreeBranch!.isNotEmpty) ...[
            const SizedBox(height: 8),
            _SubagentInnerWell(
              isPill: true,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(CupertinoIcons.tuningfork, size: 12, color: t.dusk),
                  const SizedBox(width: 5),
                  Flexible(
                    child: Text(
                      '独立分支：${item.worktreeBranch}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, fontFamily: 'monospace', color: t.text2),
                    ),
                  ),
                ],
              ),
            ),
          ],
          GrassBagSmoothDisclosure(
            expanded: item.outputPreview.isNotEmpty,
            duration: const Duration(milliseconds: 200),
            child: Padding(
              padding: const EdgeInsets.only(top: 9),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 140),
                child: _SubagentInnerWell(
                  borderRadius: 12,
                  width: double.infinity,
                  clipBehavior: Clip.antiAlias,
                  padding: const EdgeInsets.all(10),
                  child: SingleChildScrollView(
                    physics: const BouncingScrollPhysics(),
                    child: SelectableText(
                      item.outputPreview,
                      contextMenuBuilder: buildGrassBagEditableContextMenu,
                      style: TextStyle(fontSize: 12, height: 1.4, color: t.text2),
                    ),
                  ),
                ),
              ),
            ),
          ),
          if ((onPrompt != null && (isRunning || isPending)) ||
              onInspect != null ||
              onInterrupt != null) ...[
            const SizedBox(height: 11),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (onPrompt != null && (isRunning || isPending))
                  GrassBagSpringTap(
                    onTap: onPrompt!,
                    enablePointerGlow: false,
                    haptic: true,
                    child: _SubagentInnerWell(
                      isPill: true,
                      interactive: true,
                      tintColor: t.primarySoft,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(CupertinoIcons.chat_bubble_text_fill, size: 12, color: t.primary),
                          const SizedBox(width: 5),
                          Text(
                            '补充指令',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                          ),
                        ],
                      ),
                    ),
                  ),
              if (onInspect != null)
                GrassBagSpringTap(
                  onTap: onInspect!,
                  enablePointerGlow: false,
                  haptic: true,
                  child: _SubagentInnerWell(
                    isPill: true,
                    interactive: true,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.arrow_up_right_square, size: 12, color: t.text2),
                        const SizedBox(width: 5),
                        Text(
                          '查看会话',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2),
                        ),
                      ],
                    ),
                  ),
                ),
              if (onInterrupt != null)
                GrassBagSpringTap(
                  onTap: onInterrupt!,
                  enablePointerGlow: false,
                  haptic: true,
                  child: _SubagentInnerWell(
                    isPill: true,
                    interactive: true,
                    tintColor: t.errSoft,
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.stop_circle_fill, size: 12, color: t.err),
                        const SizedBox(width: 5),
                        Text(
                          '中断',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.err),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

/// Borderless recessed inner well for nesting inside [GrassBagCard] across
/// all [GrassBagGlassTier] modes. Uses [GrassBagFresnelGlassSurface]
/// (`innerWell: true`) in Liquid/Frosted and High Contrast modes, and a pure
/// borderless tonal [ShapeDecoration] in Solid mode so no second wireframe
/// outline leaks inside the parent card's hairline edge.
class _SubagentInnerWell extends StatelessWidget {
  const _SubagentInnerWell({
    required this.child,
    this.borderRadius = 12,
    this.isPill = false,
    this.interactive = false,
    this.padding,
    this.width,
    this.tintColor,
    this.clipBehavior = Clip.none,
  });

  final Widget child;
  final double borderRadius;
  final bool isPill;
  final bool interactive;
  final EdgeInsetsGeometry? padding;
  final double? width;
  final Color? tintColor;
  final Clip clipBehavior;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;

    if (!isSolid || highContrast) {
      return GrassBagFresnelGlassSurface(
        borderRadius: borderRadius,
        isPill: isPill,
        innerWell: true,
        elevated: false,
        interactive: interactive,
        paintTopSheen: false,
        padding: padding,
        width: width,
        tintColor: tintColor,
        clipBehavior: clipBehavior,
        child: child,
      );
    }

    final solidColor = tintColor ??
        (t.isDark ? Colors.white.withValues(alpha: 0.088) : const Color(0x0F122436));
    final ShapeBorder shape = isPill
        ? const StadiumBorder()
        : RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(borderRadius));

    Widget body = (padding != null || width != null)
        ? Container(width: width, padding: padding, child: child)
        : child;
    if (clipBehavior != Clip.none) {
      body = isPill
          ? ClipRRect(
              borderRadius: BorderRadius.circular(999),
              clipBehavior: clipBehavior,
              child: body,
            )
          : ClipRSuperellipse(
              borderRadius: BorderRadius.circular(borderRadius),
              clipBehavior: clipBehavior,
              child: body,
            );
    }

    return DecoratedBox(
      decoration: ShapeDecoration(color: solidColor, shape: shape),
      child: body,
    );
  }
}

class _SubagentPromptDialogBody extends ConsumerStatefulWidget {
  const _SubagentPromptDialogBody({required this.sub, this.onDraftChanged});
  final SubagentItem sub;
  final ValueChanged<bool>? onDraftChanged;

  @override
  ConsumerState<_SubagentPromptDialogBody> createState() => _SubagentPromptDialogBodyState();
}

class _SubagentPromptDialogBodyState extends ConsumerState<_SubagentPromptDialogBody> {
  final _textCtrl = TextEditingController();
  bool _sending = false;
  String? _err;

  @override
  void dispose() {
    _textCtrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_sending) return;
    final msg = _textCtrl.text.trim();
    if (msg.isEmpty) {
      setState(() => _err = '请输入要发送给子代理的指令');
      return;
    }
    setState(() {
      _sending = true;
      _err = null;
    });
    final ok = await ref.read(appProvider.notifier).promptSubagent(widget.sub.id, msg);
    if (!mounted) return;
    if (ok) {
      widget.onDraftChanged?.call(false);
      Navigator.of(context).pop();
    } else {
      setState(() {
        _sending = false;
        _err = '发送失败，请检查主机连接状态后重试';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final tier = ref.watch(appProvider.select((s) => s.glassTier));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        GrassBagTextField(
          controller: _textCtrl,
          autofocus: true,
          insideGlass: true,
          minLines: 2,
          maxLines: 4,
          hasError: _err != null,
          onChanged: (v) {
            widget.onDraftChanged?.call(v.trim().isNotEmpty);
            if (_err != null) setState(() => _err = null);
          },
          placeholder: '例如：顺便检查边界条件并补一条回归单测…',
          fontSize: 14,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        ),
        if (_err != null) ...[
          const SizedBox(height: 6),
          Text(_err!, style: TextStyle(fontSize: 12, color: t.err)),
        ],
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '取消',
                tier: tier,
                insideGlass: true,
                onTap: _sending ? null : () => unawaited(Navigator.of(context).maybePop()),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: _sending ? '发送中…' : '发送指令',
                tier: tier,
                insideGlass: true,
                enabled: !_sending,
                onTap: _sending ? null : _submit,
              ),
            ),
          ],
        ),
      ],
    );
  }
}
