import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show Colors, Divider, Material, MaterialType;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityData;

import '../../state/app_state.dart';
import '../../state/approval_policy.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import 'approval_actions.dart';
import 'grassbag_sheets.dart';

/// Opens the consolidated Pending Inbox modal sheet as a true Apple iOS 27
/// bottom-anchored Liquid Glass sheet (`BackdropFilter(sigma: 24)` + flat
/// luminous [GrassBagFresnelGlassSurface]) gathering all actionable items:
/// - Pending approvals & dynamic plugin authorizations
/// - Pending user questions
/// - Failed background jobs
/// - Queued & unsent offline outbox messages
Future<void> showPendingInboxSheet(
  BuildContext context,
  WidgetRef ref, {
  bool backgroundOnly = false,
  VoidCallback? onOpenJobs,
  VoidCallback? onOpenHosts,
  VoidCallback? onNavigateToChat,
}) {
  final t = GrassBagTokens.of(context);
  final reduceMotion = GrassBagMotion.reduceMotion(context);
  final scrimColor = t.isDark
      ? const Color(0x4C050A14)
      : const Color(0x220E1D30);

  HapticFeedback.selectionClick();
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '关闭',
    barrierColor: Colors.transparent,
    transitionDuration: reduceMotion
        ? const Duration(milliseconds: 110)
        : const Duration(milliseconds: 260),
    transitionBuilder: (ctx, anim, _, child) {
      final curved = CurvedAnimation(
        parent: anim,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      return Stack(
        fit: StackFit.expand,
        children: [
          FadeTransition(
            opacity: curved,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => Navigator.of(ctx).maybePop(),
              child: ColoredBox(color: scrimColor),
            ),
          ),
          SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 0.14),
              end: Offset.zero,
            ).animate(curved),
            child: child,
          ),
        ],
      );
    },
    pageBuilder: (dialogCtx, _, __) => _PendingInboxLiquidGlassSheet(
      backgroundOnly: backgroundOnly,
      onOpenJobs: onOpenJobs,
      onOpenHosts: onOpenHosts,
      onNavigateToChat: onNavigateToChat,
    ),
  );
}

class _PendingInboxLiquidGlassSheet extends ConsumerStatefulWidget {
  const _PendingInboxLiquidGlassSheet({
    required this.backgroundOnly,
    this.onOpenJobs,
    this.onOpenHosts,
    this.onNavigateToChat,
  });

  final bool backgroundOnly;
  final VoidCallback? onOpenJobs;
  final VoidCallback? onOpenHosts;
  final VoidCallback? onNavigateToChat;

  @override
  ConsumerState<_PendingInboxLiquidGlassSheet> createState() =>
      _PendingInboxLiquidGlassSheetState();
}

class _PendingInboxLiquidGlassSheetState
    extends ConsumerState<_PendingInboxLiquidGlassSheet> {
  double _dragOffset = 0.0;
  bool _expanded = false;

  void _onDragUpdate(DragUpdateDetails d) {
    final next = _dragOffset + d.delta.dy;
    setState(() {
      _dragOffset = next < 0 ? (next * 0.35).clamp(-36.0, 0.0) : next;
    });
  }

  void _onDragEnd(DragEndDetails d) {
    final vel = d.primaryVelocity ?? 0.0;
    if (_dragOffset > 72.0 || vel > 520.0) {
      Navigator.of(context).maybePop();
      return;
    }
    if (_dragOffset < -20.0 || vel < -480.0) {
      GrassBagHaptics.selection();
      setState(() {
        _expanded = true;
        _dragOffset = 0.0;
      });
      return;
    }
    setState(() => _dragOffset = 0.0);
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final size = MediaQuery.sizeOf(context);
    final viewPad = MediaQuery.viewPaddingOf(context);
    final kbInset = MediaQuery.viewInsetsOf(context).bottom;
    final isDesktop = size.width >= 680;

    final ambientTier = resolveAmbientGlassTier(context);
    final requestedTier = ref.watch(appProvider.select((s) => s.glassTier));
    final effectiveTier = resolveEffectiveGlassTier(context, requestedTier);
    final tier =
        effectiveTier.index > ambientTier.index ? effectiveTier : ambientTier;
    final isSolid = tier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency || isSolid;
    final useLiveBackdrop = !highContrast && !reduceTransparency;

    final topMargin = viewPad.top + (isDesktop ? 40.0 : 54.0);
    final bottomMargin = math.max(
      isDesktop ? 24.0 : (viewPad.bottom > 0 ? viewPad.bottom + 8.0 : 12.0),
      kbInset + 10.0,
    );
    final availableH =
        (size.height - topMargin - bottomMargin).clamp(240.0, size.height);
    final maxSheetH = _expanded
        ? availableH
        : math.min(availableH, isDesktop ? 660.0 : 684.0);

    final totalCount = ref.watch(
      appProvider.select((s) {
        final ctrl = ref.read(appProvider.notifier);
        final pendingCount = s.pendingInteractions
            .where((i) => !widget.backgroundOnly || !ctrl.interactionInCurrentChat(i))
            .length;
        final queuedCount = ctrl
            .queuedSessionsForActiveHost()
            .where((e) => !widget.backgroundOnly || !e.isActive)
            .fold<int>(0, (sum, e) => sum + e.items.length);
        return pendingCount +
            s.failedJobs.length +
            s.unsentOutboxForActiveHost.length +
            queuedCount;
      }),
    );

    const sheetRadius = 30.0;
    final sheetTint = t.isDark
        ? Color.lerp(t.cardSolid, Colors.black, 0.22)!.withValues(
            alpha: tier == GrassBagGlassTier.liquid ? 0.50 : 0.62,
          )
        : Colors.white.withValues(
            alpha: tier == GrassBagGlassTier.liquid ? 0.66 : 0.78,
          );

    final sheetContent = GrassBagGlassTierScope(
      tier: tier,
      child: Material(
        type: MaterialType.transparency,
        child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Drag handle + minimalist iOS 27 header
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onVerticalDragUpdate: isDesktop ? null : _onDragUpdate,
            onVerticalDragEnd: isDesktop ? null : _onDragEnd,
            onDoubleTap: () {
              GrassBagHaptics.selection();
              setState(() => _expanded = !_expanded);
            },
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 9, 14, 10),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!isDesktop)
                    Container(
                      width: 36,
                      height: 4,
                      margin: const EdgeInsets.only(bottom: 11),
                      decoration: BoxDecoration(
                        color: t.isDark
                            ? Colors.white.withValues(alpha: 0.28)
                            : Colors.black.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(99),
                      ),
                    ),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      GrassBagFrostedIconBadge(
                        icon: CupertinoIcons.tray_fill,
                        accent: t.primary,
                        size: 32,
                        borderRadius: 10,
                        iconSize: 15.5,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    '待处理收件箱',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 16.5,
                                      fontWeight: FontWeight.w700,
                                      letterSpacing: -0.35,
                                      color: t.text,
                                    ),
                                  ),
                                ),
                                if (totalCount > 0) ...[
                                  const SizedBox(width: 7),
                                  _InboxCountPill(
                                    count: totalCount,
                                    accent: t.primary,
                                  ),
                                ],
                              ],
                            ),
                            if (widget.backgroundOnly) ...[
                              const SizedBox(height: 1.5),
                              Text(
                                '其他对话的待处理项',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.8,
                                  color: t.text3,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      GrassBagGlassCircleButton(
                        key: const ValueKey('inbox-close-button'),
                        icon: CupertinoIcons.xmark,
                        tier: tier,
                        size: 32,
                        iconSize: 13.5,
                        iconColor: t.text2,
                        tooltip: '关闭',
                        clearGlass: true,
                        useOwnLayer: false,
                        tintColor: isSolid
                            ? (t.isDark
                                ? Colors.white.withValues(alpha: 0.10)
                                : Colors.black.withValues(alpha: 0.06))
                            : null,
                        onTap: () => Navigator.of(context).maybePop(),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),

          // Scrollable / shrink-wrapped body
          Flexible(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
              child: _PendingInboxSheetBody(
                backgroundOnly: widget.backgroundOnly,
                onOpenJobs: widget.onOpenJobs,
                onOpenHosts: widget.onOpenHosts,
                onNavigateToChat: widget.onNavigateToChat,
              ),
            ),
          ),
        ],
      ),
      ),
    );

    Widget glassShell;
    if (useLiveBackdrop) {
      glassShell = ClipRSuperellipse(
        borderRadius: BorderRadius.circular(sheetRadius),
        child: BackdropFilter(
          key: const ValueKey('inbox-live-backdrop-filter'),
          filter: ui.ImageFilter.blur(
            sigmaX: 24,
            sigmaY: 24,
            tileMode: ui.TileMode.clamp,
          ),
          child: GrassBagFresnelGlassSurface(
            key: const ValueKey('inbox-sheet-glass-surface'),
            borderRadius: sheetRadius,
            elevated: false,
            innerWell: false,
            paintTopSheen: false,
            tintColor: sheetTint,
            clipBehavior: Clip.antiAlias,
            child: sheetContent,
          ),
        ),
      );
    } else {
      glassShell = DecoratedBox(
        key: const ValueKey('inbox-sheet-solid-surface'),
        decoration: ShapeDecoration(
          color: t.cardSolid,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(sheetRadius),
            side: highContrast
                ? BorderSide(color: t.sepStrong, width: 1.0)
                : BorderSide.none,
          ),
        ),
        child: ClipRSuperellipse(
          borderRadius: BorderRadius.circular(sheetRadius),
          child: sheetContent,
        ),
      );
    }

    return PopScope(
      canPop: true,
      child: Focus(
        autofocus: GrassBagAppleNativeUi.isMacOs,
        onKeyEvent: (_, event) {
          if (event is KeyDownEvent &&
              (event.logicalKey == LogicalKeyboardKey.escape ||
                  (event.logicalKey == LogicalKeyboardKey.keyW &&
                      HardwareKeyboard.instance.isMetaPressed))) {
            Navigator.of(context).maybePop();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: Align(
          alignment: isDesktop ? Alignment.center : Alignment.bottomCenter,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              isDesktop ? 24 : 10,
              topMargin,
              isDesktop ? 24 : 10,
              bottomMargin,
            ),
            child: Transform.translate(
              offset: Offset(0, _dragOffset),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: isDesktop ? 520 : double.infinity,
                  maxHeight: maxSheetH,
                ),
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {},
                  child: glassShell,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ApprovalPreviewData {
  const _ApprovalPreviewData({
    required this.fullSummary,
    required this.isRuntimeModule,
    required this.isCodeLike,
    this.primaryCode,
    this.targetPath,
    this.moduleName,
    this.proseText,
  });

  final String fullSummary;
  final bool isRuntimeModule;
  final bool isCodeLike;
  final String? primaryCode;
  final String? targetPath;
  final String? moduleName;
  final String? proseText;

  bool get isExpandable {
    final code = primaryCode ?? '';
    if (code.length > 76 || code.contains('\n')) return true;
    final prose = proseText ?? '';
    if (prose.length > 84 || prose.contains('\n')) return true;
    return false;
  }
}

class _PendingInboxSheetBody extends ConsumerStatefulWidget {
  const _PendingInboxSheetBody({
    required this.backgroundOnly,
    this.onOpenJobs,
    this.onOpenHosts,
    this.onNavigateToChat,
  });

  final bool backgroundOnly;
  final VoidCallback? onOpenJobs;
  final VoidCallback? onOpenHosts;
  final VoidCallback? onNavigateToChat;

  @override
  ConsumerState<_PendingInboxSheetBody> createState() =>
      _PendingInboxSheetBodyState();
}

class _PendingInboxSheetBodyState
    extends ConsumerState<_PendingInboxSheetBody> {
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

  _ApprovalPreviewData _parseApprovalPreview(
    PendingInteraction item,
    AgentKernelPort kernel,
  ) {
    final p = item.payload;
    final kind = kernel.classifyInteractionKind(item.kind);
    if (kind == InteractionKind.runtimeModuleApproval) {
      final approval = kernel.decodeRuntimeModuleApproval(
        interactionId: item.id,
        wireKind: item.kind,
        payload: p,
        defaultModuleName: '动态插件',
        defaultSummary: '请求运行动态插件',
      );
      if (approval != null) {
        return _ApprovalPreviewData(
          fullSummary: '${approval.moduleName} · ${approval.summary}',
          isRuntimeModule: true,
          isCodeLike: false,
          moduleName: approval.moduleName,
          proseText: approval.summary,
        );
      }
    }

    final args = p['args'] is Map
        ? p['args'] as Map
        : (p['input'] is Map ? p['input'] as Map : null);
    final cmd =
        (p['command'] ?? args?['command'] ?? args?['cmd'])?.toString().trim();
    final targetPath = (p['file_path'] ??
            p['filePath'] ??
            p['path'] ??
            args?['file_path'] ??
            args?['filePath'] ??
            args?['path'])
        ?.toString()
        .trim();
    final tool =
        (p['tool'] ?? p['toolName'] ?? p['name'] ?? '').toString().trim();
    final desc =
        (p['description'] ?? p['reason'] ?? p['title'] ?? '').toString().trim();

    if (cmd != null && cmd.isNotEmpty) {
      final hasSeparateTarget = targetPath != null &&
          targetPath.isNotEmpty &&
          !cmd.contains(targetPath);
      return _ApprovalPreviewData(
        fullSummary: hasSeparateTarget ? '$cmd\n目标：$targetPath' : cmd,
        isRuntimeModule: false,
        isCodeLike: true,
        primaryCode: cmd,
        targetPath: hasSeparateTarget ? targetPath : null,
      );
    }

    if (targetPath != null && targetPath.isNotEmpty) {
      final prefix = tool.isNotEmpty ? '$tool · ' : '';
      final full = '$prefix$targetPath${desc.isNotEmpty ? '\n$desc' : ''}';
      return _ApprovalPreviewData(
        fullSummary: full,
        isRuntimeModule: false,
        isCodeLike: true,
        primaryCode: prefix.isNotEmpty ? '$prefix$targetPath' : targetPath,
        proseText: desc.isNotEmpty ? desc : null,
      );
    }

    if (tool.isNotEmpty && desc.isNotEmpty) {
      return _ApprovalPreviewData(
        fullSummary: '$tool · $desc',
        isRuntimeModule: false,
        isCodeLike: false,
        moduleName: tool,
        proseText: desc,
      );
    }
    if (tool.isNotEmpty) {
      return _ApprovalPreviewData(
        fullSummary: '请求执行 $tool',
        isRuntimeModule: false,
        isCodeLike: true,
        primaryCode: tool,
      );
    }
    if (desc.isNotEmpty) {
      return _ApprovalPreviewData(
        fullSummary: desc,
        isRuntimeModule: false,
        isCodeLike: false,
        proseText: desc,
      );
    }
    return const _ApprovalPreviewData(
      fullSummary: '等待确认的高危操作',
      isRuntimeModule: false,
      isCodeLike: false,
      proseText: '等待确认的高危操作',
    );
  }

  String _questionSummary(PendingInteraction item) {
    final p = item.payload;
    final qs = p['questions'];
    if (qs is List && qs.isNotEmpty && qs.first is Map) {
      final qMap = qs.first as Map;
      final text =
          (qMap['question'] ?? qMap['title'] ?? qMap['text'] ?? '')
              .toString()
              .trim();
      final countPrefix = qs.length > 1 ? '（共 ${qs.length} 题）' : '';
      if (text.isNotEmpty) return '$countPrefix$text';
    }
    return (p['title'] ?? p['prompt'] ?? '助手正在等待你的回答').toString();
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

  void _toggleExpanded(String id) {
    GrassBagHaptics.selection();
    setState(() {
      if (!_expandedInteractionIds.add(id)) {
        _expandedInteractionIds.remove(id);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          isDshConnected: s.isDshConnected,
          pendingInteractions: s.pendingInteractions,
          queueScope: s.queueScope,
          failedJobsCount: s.failedJobs.length,
          outbox: s.pendingOutbox,
          sessions: s.sessions,
          refreshing: s.loadingSessions,
          queuedMessages: s.queuedMessages,
          backgroundQueueRevision: s.backgroundQueueRevision,
        ),
      ),
    );
    final fullState = ref.read(appProvider);
    final kernel = fullState.kernel;
    final sessionTitles = <String, String>{
      for (final s in fullState.sessions) s.id: s.title,
    };
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final requestedTier = slice.glassTier;
    final effectiveTier = resolveEffectiveGlassTier(context, requestedTier);
    final tier =
        effectiveTier.index > ambientTier.index ? effectiveTier : ambientTier;
    final connected = slice.isDshConnected;

    final pending = fullState.pendingInteractions.where(
      (item) => !widget.backgroundOnly || !ctrl.interactionInCurrentChat(item),
    );
    final approvals = pending
        .where(
          (i) =>
              kernel.classifyInteractionKind(i.kind) !=
              InteractionKind.userQuestions,
        )
        .toList(growable: false);
    final questions = pending
        .where(
          (i) =>
              kernel.classifyInteractionKind(i.kind) ==
              InteractionKind.userQuestions,
        )
        .toList(growable: false);
    final failedJobs = fullState.failedJobs;
    final unsentItems = fullState.unsentOutboxForActiveHost;
    bool missing(PendingOutboxItem item) =>
        connected && !fullState.knowsOutboxDestination(item);

    Widget restoreButton(PendingOutboxItem item) {
      if (missing(item)) {
        return GrassBagPrimaryGlassButton(
          label: slice.refreshing ? '刷新中…' : '刷新会话',
          icon: CupertinoIcons.arrow_clockwise,
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          tier: tier,
          insideGlass: true,
          onTap: slice.refreshing
              ? null
              : () {
                  final now = ref.read(appProvider);
                  if (now.activeHostId != item.hostId ||
                      now.isTemporaryChat ||
                      !now.isDshConnected ||
                      now.loadingSessions ||
                      !now.pendingOutbox.contains(item)) {
                    return;
                  }
                  unawaited(ctrl.refreshSessionsList());
                },
        );
      }
      return GrassBagPrimaryGlassButton(
        label: '恢复到输入框',
        icon: CupertinoIcons.arrow_uturn_left,
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        tier: tier,
        insideGlass: true,
        onTap: () {
          if (!ctrl.restoreOutboxEntryToDraft(item) || !context.mounted) return;
          Navigator.of(context).pop();
          widget.onNavigateToChat?.call();
        },
      );
    }

    bool stillQueued(String sid, QueuedMessageItem item) {
      return mounted &&
          ctrl.isCurrentQueuedInboxRow(slice.queueScope, sid, item);
    }

    final queuedSessions = ctrl
        .queuedSessionsForActiveHost()
        .where((entry) => !widget.backgroundOnly || !entry.isActive)
        .toList(growable: false);
    final queuedCount =
        queuedSessions.fold<int>(0, (sum, entry) => sum + entry.items.length);
    final total = approvals.length +
        questions.length +
        failedJobs.length +
        unsentItems.length +
        queuedCount;

    if (total == 0) {
      return SingleChildScrollView(
        physics: const ClampingScrollPhysics(),
        child: KeyedSubtree(
          key: const ValueKey('inbox-empty-hero-state'),
          child: GrassBagFramelessEmptyState(
            icon: CupertinoIcons.checkmark_seal_fill,
            accentColor: t.ok,
            title: '全部已处理',
            subtitle: '暂无待处理项。',
            padding: const EdgeInsets.fromLTRB(20, 26, 20, 32),
          ),
        ),
      );
    }

    return _InboxEdgeFadeScrollView(
      child: AnimatedSize(
        duration:
            GrassBagMotion.duration(context, const Duration(milliseconds: 180)),
        curve: Curves.easeOutCubic,
        alignment: Alignment.topCenter,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (!connected && (approvals.isNotEmpty || questions.isNotEmpty)) ...[
              _InboxUnifiedGroup(
                key: const ValueKey('inbox-offline-banner'),
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    child: Row(
                      children: [
                        GrassBagFrostedIconBadge(
                          icon: CupertinoIcons.wifi_slash,
                          accent: t.warn,
                          size: 28,
                          borderRadius: 8.5,
                          iconSize: 14,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                '当前主机尚未连接',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: -0.15,
                                  color: t.text,
                                ),
                              ),
                              const SizedBox(height: 1.5),
                              Text(
                                '主机未连接，请先重连后再操作。',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  height: 1.35,
                                  color: t.text3,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        _InboxSlimPillButton(
                          label: '重连',
                          variant: _InboxPillVariant.tintedPrimary,
                          height: 30,
                          padding: const EdgeInsets.symmetric(horizontal: 11),
                          onTap: () => unawaited(
                            ctrl.syncStalledStream(showFeedback: true),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
            ],

            // 1. Pending Approvals & Dynamic Plugin Authorizations (single unified translucent group)
            if (approvals.isNotEmpty) ...[
              _InboxSectionHeader(
                title: '待审批操作',
                count: approvals.length,
                accent: t.warn,
              ),
              _InboxUnifiedGroup(
                key: const ValueKey('inbox-approvals-group'),
                dividerIndent: 48,
                children: [
                  for (final item in approvals)
                    Builder(
                      builder: (_) {
                        final busy = _busyInteractionIds.contains(item.id);
                        final expanded =
                            _expandedInteractionIds.contains(item.id);
                        final preview = _parseApprovalPreview(item, kernel);
                        final isHighRisk =
                            approvalRequiresOneOff(preview.fullSummary);
                        final accent = preview.isRuntimeModule
                            ? t.dusk
                            : (isHighRisk ? t.err : t.warn);
                        final headerIcon = preview.isRuntimeModule
                            ? CupertinoIcons.cube_box_fill
                            : (isHighRisk
                                ? CupertinoIcons.exclamationmark_shield_fill
                                : (preview.isCodeLike
                                    ? CupertinoIcons
                                        .chevron_left_slash_chevron_right
                                    : CupertinoIcons.shield_lefthalf_fill));
                        final tagLabel = preview.isRuntimeModule
                            ? '动态模块'
                            : (isHighRisk ? '高风险' : '待授权');

                        return Padding(
                          key: ValueKey('inbox-approval-card-${item.id}'),
                          padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              // Row 1: Calm frosted icon badge + title + subtle type pill + inline chat link
                              Row(
                                children: [
                                  GrassBagFrostedIconBadge(
                                    icon: headerIcon,
                                    accent: accent,
                                    size: 28,
                                    borderRadius: 8.5,
                                    iconSize: 14,
                                  ),
                                  const SizedBox(width: 9),
                                  Expanded(
                                    child: Row(
                                      children: [
                                        Flexible(
                                          child: Text(
                                            _sessionTitle(
                                              sessionTitles,
                                              item.sessionId ??
                                                  item.payload['sessionId']
                                                      ?.toString(),
                                            ),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13.4,
                                              fontWeight: FontWeight.w600,
                                              letterSpacing: -0.2,
                                              color: t.text,
                                            ),
                                          ),
                                        ),
                                        const SizedBox(width: 6),
                                        _InboxTypeTag(
                                          label: tagLabel,
                                          accent: accent,
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  _InboxInlineDisclosureLink(
                                    label: '查看对话',
                                    semanticsLabel: '前往对话查看请求',
                                    onTap: () {
                                      if (!ref
                                          .read(appProvider)
                                          .pendingInteractions
                                          .contains(item)) {
                                        return;
                                      }
                                      Navigator.of(context).pop();
                                      ctrl.openInboxInteraction(item);
                                      widget.onNavigateToChat?.call();
                                    },
                                  ),
                                ],
                              ),

                              const SizedBox(height: 8),

                              // Row 2: Airy 2px semantic accent bar + clean monospace code (ZERO nested dark box!)
                              Padding(
                                padding: const EdgeInsets.only(left: 37),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    if (preview.isCodeLike &&
                                        preview.primaryCode != null)
                                      _InboxCodeAccentSnippet(
                                        key: ValueKey(
                                          'inbox-code-snippet-${item.id}',
                                        ),
                                        code: preview.primaryCode!,
                                        targetPath: preview.targetPath,
                                        proseNote: preview.proseText,
                                        accent: accent,
                                        expanded: expanded,
                                        expandable: preview.isExpandable,
                                        onToggleExpand: () =>
                                            _toggleExpanded(item.id),
                                      )
                                    else
                                      GestureDetector(
                                        behavior: HitTestBehavior.opaque,
                                        onTap: preview.isExpandable
                                            ? () => _toggleExpanded(item.id)
                                            : null,
                                        child: AnimatedSize(
                                          duration: GrassBagMotion.duration(
                                            context,
                                            GrassBagMotion.disclosureDuration,
                                          ),
                                          curve: Curves.easeOutCubic,
                                          alignment: Alignment.topLeft,
                                          child: preview.moduleName != null &&
                                                  preview.proseText != null
                                              ? Text.rich(
                                                  TextSpan(
                                                    children: [
                                                      TextSpan(
                                                        text:
                                                            preview.moduleName!,
                                                        style: TextStyle(
                                                          fontSize: 12.1,
                                                          fontWeight:
                                                              FontWeight.w600,
                                                          height: 1.40,
                                                          color: t.text,
                                                        ),
                                                      ),
                                                      TextSpan(
                                                        text:
                                                            ' · ${preview.proseText!}',
                                                        style: TextStyle(
                                                          fontSize: 12.0,
                                                          height: 1.40,
                                                          color: t.text2,
                                                        ),
                                                      ),
                                                    ],
                                                  ),
                                                  maxLines: expanded ? null : 2,
                                                  overflow: expanded
                                                      ? TextOverflow.visible
                                                      : TextOverflow.ellipsis,
                                                )
                                              : Text(
                                                  preview.proseText ??
                                                      preview.fullSummary,
                                                  maxLines: expanded ? null : 2,
                                                  overflow: expanded
                                                      ? TextOverflow.visible
                                                      : TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 12.5,
                                                    height: 1.42,
                                                    color: t.text2,
                                                  ),
                                                ),
                                        ),
                                      ),

                                    const SizedBox(height: 9),

                                    // Row 3: Unified compact 32pt Apple-proportioned action row
                                    _InboxApprovalActionBar(
                                      key: ObjectKey(item),
                                      request: item,
                                      target: preview.fullSummary,
                                      busy: busy,
                                      highRisk: isHighRisk,
                                      onDecision: (decision) =>
                                          _resolveApproval(item.id, decision),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                ],
              ),
              const SizedBox(height: 10),
            ],

            // 2. Pending User Questions (unified translucent group + consistent compact pill CTA)
            if (questions.isNotEmpty) ...[
              _InboxSectionHeader(
                title: '待回答提问',
                count: questions.length,
                accent: t.primary,
              ),
              _InboxUnifiedGroup(
                key: const ValueKey('inbox-questions-group'),
                dividerIndent: 48,
                children: [
                  for (final item in questions)
                    Padding(
                      key: ValueKey('inbox-question-card-${item.id}'),
                      padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              GrassBagFrostedIconBadge(
                                icon: CupertinoIcons.chat_bubble_text_fill,
                                accent: t.primary,
                                size: 28,
                                borderRadius: 8.5,
                                iconSize: 14,
                              ),
                              const SizedBox(width: 9),
                              Expanded(
                                child: Text(
                                  _sessionTitle(
                                    sessionTitles,
                                    item.sessionId ??
                                        item.payload['sessionId']?.toString(),
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13.4,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: -0.2,
                                    color: t.text,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              _InboxTypeTag(label: '待回答', accent: t.primary),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Padding(
                            padding: const EdgeInsets.only(left: 37),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  _questionSummary(item),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    height: 1.42,
                                    color: t.text2,
                                  ),
                                ),
                                const SizedBox(height: 9),
                                _InboxSlimPillButton(
                                  label: '前往回答',
                                  icon: CupertinoIcons.arrow_right,
                                  trailingIcon: true,
                                  variant: _InboxPillVariant.tintedPrimary,
                                  height: 32,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 13,
                                  ),
                                  onTap: () {
                                    Navigator.of(context).pop();
                                    ctrl.openInboxInteraction(item);
                                    widget.onNavigateToChat?.call();
                                  },
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 10),
            ],

            // 3. Failed Background Jobs (unified translucent group)
            if (failedJobs.isNotEmpty) ...[
              _InboxSectionHeader(
                title: '失败的后台任务',
                count: failedJobs.length,
                accent: t.err,
              ),
              _InboxUnifiedGroup(
                key: const ValueKey('inbox-jobs-group'),
                dividerIndent: 48,
                children: [
                  for (final job in failedJobs)
                    Padding(
                      key: ValueKey('inbox-job-card-${job.id}'),
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          GrassBagFrostedIconBadge(
                            icon: CupertinoIcons.exclamationmark_triangle_fill,
                            accent: t.err,
                            size: 28,
                            borderRadius: 8.5,
                            iconSize: 14,
                          ),
                          const SizedBox(width: 9),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  job.command.trim().isNotEmpty
                                      ? job.command.trim()
                                      : job.id,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 11.8,
                                    fontWeight: FontWeight.w600,
                                    height: 1.35,
                                    color: t.text,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '状态：${job.status}${job.startedAtLabel.isNotEmpty ? ' · ${job.startedAtLabel}' : ''}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.2,
                                    color: t.isDark
                                        ? Color.lerp(t.err, Colors.white, 0.24)!
                                        : t.err,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          _InboxSlimPillButton(
                            label: '查看任务',
                            variant: _InboxPillVariant.neutral,
                            height: 30,
                            padding: const EdgeInsets.symmetric(horizontal: 11),
                            onTap: () {
                              Navigator.of(context).pop();
                              if (widget.onOpenJobs != null) {
                                widget.onOpenJobs!();
                              } else {
                                ctrl.handleNotificationOpened(
                                  {'kind': 'job', 'jobId': job.id},
                                );
                              }
                            },
                          ),
                        ],
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 12),
            ],

            // 3.5. Active & Background Queued Messages
            if (queuedSessions.isNotEmpty) ...[
              _InboxSectionHeader(
                title: '待发排队消息',
                count: queuedCount,
                accent: t.primary,
              ),
              _InboxUnifiedGroup(
                dividerIndent: 48,
                children: [
                  for (final entry in queuedSessions)
                    for (final q in entry.items)
                      Padding(
                        key: ValueKey('inbox-queued-card-${q.id}'),
                        padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                GrassBagFrostedIconBadge(
                                  icon: q.mode == 'steer'
                                      ? CupertinoIcons.arrow_turn_up_right
                                      : CupertinoIcons.clock_fill,
                                  accent: t.primary,
                                  size: 28,
                                  borderRadius: 8.5,
                                  iconSize: 14,
                                ),
                                const SizedBox(width: 9),
                                Expanded(
                                  child: Text.rich(
                                    TextSpan(
                                      children: [
                                        TextSpan(
                                          text: entry.sessionTitle,
                                          style: TextStyle(
                                            fontSize: 13.2,
                                            fontWeight: FontWeight.w600,
                                            letterSpacing: -0.2,
                                            color: t.text,
                                          ),
                                        ),
                                        TextSpan(
                                          text:
                                              ' · ${q.mode == 'steer' ? '插话引导' : '本轮后排队'}',
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            fontWeight: FontWeight.w500,
                                            color: t.text3,
                                          ),
                                        ),
                                      ],
                                    ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Padding(
                              padding: const EdgeInsets.only(left: 37),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    q.cleanDisplayText,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      height: 1.42,
                                      color: t.text2,
                                    ),
                                  ),
                                  const SizedBox(height: 9),
                                  Wrap(
                                    spacing: 8,
                                    runSpacing: 6,
                                    children: [
                                      if (entry.isActive) ...[
                                        GrassBagPrimaryGlassButton(
                                          label: '撤回至输入框',
                                          icon: CupertinoIcons.arrow_uturn_left,
                                          height: 32,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 12,
                                          ),
                                          tier: tier,
                                          insideGlass: true,
                                          onTap: () {
                                            if (!stillQueued(
                                                entry.sessionId, q)) {
                                              return;
                                            }
                                            Navigator.of(context).pop();
                                            unawaited(
                                              ctrl.recallQueuedMessage(q.id),
                                            );
                                            widget.onNavigateToChat?.call();
                                          },
                                        ),
                                        GrassBagSecondaryGlassButton(
                                          label: '移出',
                                          height: 32,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 12,
                                          ),
                                          tier: tier,
                                          insideGlass: true,
                                          destructive: true,
                                          onTap: () {
                                            if (stillQueued(
                                                entry.sessionId, q)) {
                                              unawaited(
                                                ctrl.removeQueuedMessage(q.id),
                                              );
                                            }
                                          },
                                        ),
                                      ] else
                                        GrassBagPrimaryGlassButton(
                                          label: '切换到该对话处理',
                                          icon: CupertinoIcons
                                              .arrow_right_circle,
                                          height: 32,
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 12,
                                          ),
                                          tier: tier,
                                          insideGlass: true,
                                          onTap: () {
                                            if (!stillQueued(
                                                entry.sessionId, q)) {
                                              return;
                                            }
                                            Navigator.of(context).pop();
                                            ctrl.selectSession(entry.sessionId);
                                            widget.onNavigateToChat?.call();
                                          },
                                        ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                ],
              ),
              const SizedBox(height: 12),
            ],

            // 4. Unsent Offline / Failed Outbox Messages
            if (unsentItems.isNotEmpty) ...[
              _InboxSectionHeader(
                title: '未发送消息',
                count: unsentItems.length,
                accent: t.warn,
              ),
              _InboxUnifiedGroup(
                dividerIndent: 48,
                children: [
                  for (final item in unsentItems)
                    Padding(
                      key: ValueKey('inbox-outbox-card-${item.id}'),
                      padding: const EdgeInsets.fromLTRB(12, 11, 12, 11),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Row(
                            children: [
                              GrassBagFrostedIconBadge(
                                icon: CupertinoIcons.paperplane_fill,
                                accent: t.warn,
                                size: 28,
                                borderRadius: 8.5,
                                iconSize: 14,
                              ),
                              const SizedBox(width: 9),
                              Expanded(
                                child: Text(
                                  item.sessionId.isEmpty
                                      ? '新建对话'
                                      : _sessionTitle(
                                          sessionTitles,
                                          item.sessionId,
                                        ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13.2,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: -0.2,
                                    color: t.text,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 6),
                              _InboxTypeTag(label: '未发送', accent: t.warn),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Padding(
                            padding: const EdgeInsets.only(left: 37),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item.text,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    height: 1.42,
                                    color: t.text,
                                  ),
                                ),
                                const SizedBox(height: 3),
                                Text(
                                  missing(item)
                                      ? '暂未找到原对话，消息已保留。刷新会话列表后再恢复。'
                                      : (item.errorMessage?.trim().isNotEmpty ==
                                                  true &&
                                              item.errorMessage!.trim() !=
                                                  'host_offline')
                                          ? item.errorMessage!.trim()
                                          : (connected
                                              ? '已重连，可恢复到输入框发送'
                                              : '主机未连接，请先连接后再发送'),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.2,
                                    color: t.text3,
                                  ),
                                ),
                                const SizedBox(height: 9),
                                Wrap(
                                  spacing: 7,
                                  runSpacing: 6,
                                  children: [
                                    if (connected)
                                      restoreButton(item)
                                    else
                                      GrassBagPrimaryGlassButton(
                                        label: '连接主机',
                                        icon: CupertinoIcons.link,
                                        height: 32,
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                        ),
                                        tier: tier,
                                        insideGlass: true,
                                        onTap: () {
                                          final rootCtx =
                                              grassBagNavigatorKey
                                                      .currentContext ??
                                                  Navigator.of(
                                                    context,
                                                    rootNavigator: true,
                                                  ).context;
                                          Navigator.of(context).pop();
                                          if (widget.onOpenHosts != null) {
                                            widget.onOpenHosts!();
                                          } else {
                                            scheduleMicrotask(() {
                                              if (rootCtx.mounted) {
                                                showHostQuickSheet(
                                                  rootCtx,
                                                  ref,
                                                );
                                              }
                                            });
                                          }
                                        },
                                      ),
                                    GrassBagSecondaryGlassButton(
                                      label: '复制',
                                      height: 32,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 11,
                                      ),
                                      tier: tier,
                                      insideGlass: true,
                                      onTap: () {
                                        Clipboard.setData(
                                          ClipboardData(text: item.text),
                                        );
                                        ctrl.showToast(
                                          '已复制未发送草稿',
                                          tone: ToastTone.ok,
                                        );
                                      },
                                    ),
                                    GrassBagSecondaryGlassButton(
                                      label: '移除',
                                      height: 32,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 11,
                                      ),
                                      tier: tier,
                                      insideGlass: true,
                                      destructive: true,
                                      onTap: () async {
                                        final ok =
                                            await showGrassBagConfirmDialog(
                                          context,
                                          title: '移除这条未发送消息？',
                                          message: '移除后草稿将无法找回。',
                                          confirmLabel: '确认移除',
                                          isDestructive: true,
                                        );
                                        if (ok) {
                                          ctrl.dismissOutboxEntry(item.id);
                                        }
                                      },
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Single translucent grouped platter per section (eliminates nested box-in-box
/// card stacking): items share one whisper-light glass surface separated by
/// 0.5px indented hairline dividers.
class _InboxUnifiedGroup extends StatelessWidget {
  const _InboxUnifiedGroup({
    super.key,
    required this.children,
    this.dividerIndent = 14.0,
  });

  final List<Widget> children;
  final double dividerIndent;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final bg = t.isDark
        ? Colors.white.withValues(
            alpha: isSolid
                ? 0.072
                : (ambientTier == GrassBagGlassTier.liquid ? 0.056 : 0.066),
          )
        : Colors.white.withValues(
            alpha: isSolid
                ? 0.90
                : (ambientTier == GrassBagGlassTier.liquid ? 0.62 : 0.74),
          );
    final dividerColor = t.isDark
        ? Colors.white.withValues(alpha: highContrast ? 0.18 : 0.08)
        : (highContrast ? t.sepStrong : const Color(0x140E1E32));

    final rows = <Widget>[];
    for (var i = 0; i < children.length; i++) {
      rows.add(children[i]);
      if (i < children.length - 1) {
        rows.add(
          Divider(
            height: 0.5,
            thickness: 0.5,
            indent: dividerIndent,
            endIndent: 12,
            color: dividerColor,
          ),
        );
      }
    }

    return DecoratedBox(
      decoration: ShapeDecoration(
        color: bg,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(20),
          side: highContrast
              ? BorderSide(color: t.sepStrong, width: 1.0)
              : BorderSide.none,
        ),
      ),
      child: ClipRSuperellipse(
        borderRadius: BorderRadius.circular(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: rows,
        ),
      ),
    );
  }
}

/// Airy zero-box command/path snippet: minimalist 2px semantic vertical accent
/// bar + clean 12pt monospace typography + subtle target-path meta line.
/// Completely eliminates heavy dark rectangular code boxes inside cards.
class _InboxCodeAccentSnippet extends StatelessWidget {
  const _InboxCodeAccentSnippet({
    super.key,
    required this.code,
    required this.accent,
    this.targetPath,
    this.proseNote,
    required this.expanded,
    required this.expandable,
    required this.onToggleExpand,
  });

  final String code;
  final Color accent;
  final String? targetPath;
  final String? proseNote;
  final bool expanded;
  final bool expandable;
  final VoidCallback onToggleExpand;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final barColor = (t.isDark ? Color.lerp(accent, Colors.white, 0.16)! : accent)
        .withValues(alpha: t.isDark ? 0.65 : 0.55);

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: expandable ? onToggleExpand : null,
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              width: 2.0,
              margin: const EdgeInsets.symmetric(vertical: 2),
              decoration: BoxDecoration(
                color: barColor,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: AnimatedSize(
                duration: GrassBagMotion.duration(
                  context,
                  GrassBagMotion.disclosureDuration,
                ),
                curve: Curves.easeOutCubic,
                alignment: Alignment.topLeft,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      code,
                      maxLines: expanded ? null : 2,
                      overflow: expanded
                          ? TextOverflow.visible
                          : TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12.0,
                        height: 1.40,
                        letterSpacing: -0.1,
                        color: t.text,
                      ),
                    ),
                    if (targetPath != null && targetPath!.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Row(
                        children: [
                          Icon(
                            CupertinoIcons.doc_text,
                            size: 11,
                            color: t.text3,
                          ),
                          const SizedBox(width: 4.5),
                          Expanded(
                            child: Text(
                              targetPath!,
                              maxLines: expanded ? null : 1,
                              overflow: expanded
                                  ? TextOverflow.visible
                                  : TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 10.8,
                                height: 1.32,
                                color: t.text3,
                              ),
                            ),
                          ),
                          if (expandable) ...[
                            const SizedBox(width: 6),
                            Text(
                              expanded ? '收起' : '展开',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: t.isDark
                                    ? Color.lerp(t.primary, Colors.white, 0.24)!
                                    : t.primary,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ] else if (proseNote != null && proseNote!.isNotEmpty) ...[
                      const SizedBox(height: 3.5),
                      Text(
                        proseNote!,
                        maxLines: expanded ? null : 2,
                        overflow: expanded
                            ? TextOverflow.visible
                            : TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.4,
                          height: 1.36,
                          color: t.text3,
                        ),
                      ),
                    ] else if (expandable) ...[
                      const SizedBox(height: 3),
                      Align(
                        alignment: Alignment.centerRight,
                        child: Text(
                          expanded ? '收起' : '展开全文',
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w600,
                            color: t.isDark
                                ? Color.lerp(t.primary, Colors.white, 0.24)!
                                : t.primary,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Pure alpha [ShaderMask] scroll container that stays razor-sharp when all
/// inbox items fit, and softly fades overflowing top/bottom edges via pure
/// alpha (`BlendMode.dstIn`).
class _InboxEdgeFadeScrollView extends StatefulWidget {
  const _InboxEdgeFadeScrollView({required this.child});

  final Widget child;

  @override
  State<_InboxEdgeFadeScrollView> createState() =>
      _InboxEdgeFadeScrollViewState();
}

class _InboxEdgeFadeScrollViewState extends State<_InboxEdgeFadeScrollView> {
  final ScrollController _scrollCtrl = ScrollController();
  double _topFade = 0.0;
  double _bottomFade = 0.0;

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_syncEdges);
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncEdges());
  }

  @override
  void didUpdateWidget(covariant _InboxEdgeFadeScrollView oldWidget) {
    super.didUpdateWidget(oldWidget);
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncEdges());
  }

  void _syncEdges() {
    if (!mounted || !_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    final maxExtent = pos.maxScrollExtent;
    final nextTop =
        maxExtent > 1.0 ? (pos.pixels / 18.0).clamp(0.0, 1.0) : 0.0;
    final remaining = maxExtent - pos.pixels;
    final nextBottom =
        maxExtent > 1.0 ? (remaining / 24.0).clamp(0.0, 1.0) : 0.0;
    if ((nextTop - _topFade).abs() > 0.04 ||
        (nextBottom - _bottomFade).abs() > 0.04) {
      setState(() {
        _topFade = nextTop;
        _bottomFade = nextBottom;
      });
    }
  }

  @override
  void dispose() {
    _scrollCtrl.removeListener(_syncEdges);
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scrollView = SingleChildScrollView(
      controller: _scrollCtrl,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.manual,
      physics: const ClampingScrollPhysics(),
      child: widget.child,
    );

    if (_topFade < 0.02 && _bottomFade < 0.02) {
      return NotificationListener<ScrollMetricsNotification>(
        onNotification: (_) {
          _syncEdges();
          return false;
        },
        child: scrollView,
      );
    }

    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (_) {
        _syncEdges();
        return false;
      },
      child: ShaderMask(
        key: const ValueKey('inbox-scroll-edge-fade'),
        blendMode: BlendMode.dstIn,
        shaderCallback: (bounds) {
          final h = math.max(1.0, bounds.height);
          final topStop = (_topFade * 18.0 / h).clamp(0.0, 0.14);
          final botStop = (1.0 - (_bottomFade * 24.0 / h)).clamp(0.84, 1.0);
          return LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Colors.white.withValues(alpha: 1.0 - _topFade),
              Colors.white,
              Colors.white,
              Colors.white.withValues(alpha: 1.0 - _bottomFade),
            ],
            stops: [0.0, topStop, botStop, 1.0],
          ).createShader(bounds);
        },
        child: scrollView,
      ),
    );
  }
}

/// Unified, restrained Apple-proportioned compact pill action row (`32pt`) for
/// Pending Inbox approvals: intrinsic compact capsule proportions (never
/// bloated full-width stretches), graceful wrapping at 2.0x Dynamic Type, and
/// identical safety/confirmation contracts to [ApprovalActions].
class _InboxApprovalActionBar extends ConsumerStatefulWidget {
  const _InboxApprovalActionBar({
    super.key,
    required this.request,
    required this.target,
    required this.busy,
    required this.highRisk,
    required this.onDecision,
  });

  final PendingInteraction request;
  final String target;
  final bool busy;
  final bool highRisk;
  final Future<void> Function(String decision) onDecision;

  @override
  ConsumerState<_InboxApprovalActionBar> createState() =>
      _InboxApprovalActionBarState();
}

class _InboxApprovalActionBarState
    extends ConsumerState<_InboxApprovalActionBar> {
  bool _sending = false;

  Future<void> _decide(String decision) async {
    final request = widget.request;
    if (_sending || widget.busy) return;
    bool active() {
      if (!mounted || request != widget.request) return false;
      final s = ref.read(appProvider);
      return s.isDshConnected && s.pendingInteractions.contains(request);
    }

    if (!active()) return;
    _sending = true;
    try {
      if (decision == 'always' &&
          !await confirmSessionApproval(
            context,
            request,
            target: widget.target,
            inChat: false,
          )) {
        return;
      }
      if (active()) await widget.onDecision(decision);
    } finally {
      _sending = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final connected = ref.watch(
      appProvider.select((s) => s.isDshConnected),
    );
    final enabled = connected && !widget.busy;
    final canSessionApprove = !widget.highRisk &&
        !approvalRequiresOneOff(widget.target) &&
        sessionApprovalTool(widget.request) != null;

    final allowText = widget.highRisk ? '确认本次执行' : '仅本次允许';
    final allowTap = enabled ? () => unawaited(_decide('allow')) : null;
    final sessionTap = enabled ? () => unawaited(_decide('always')) : null;
    final denyTap = enabled ? () => unawaited(_decide('deny')) : null;

    final scaledFont = MediaQuery.textScalerOf(context).scale(12.2);
    final btnHeight = math.max(32.0, scaledFont * 1.48 + 13.0);

    return Wrap(
      spacing: 7,
      runSpacing: 7,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _InboxSlimPillButton(
          label: widget.busy ? '处理中…' : allowText,
          semanticsLabel: allowText,
          variant: widget.highRisk
              ? _InboxPillVariant.destructivePrimary
              : _InboxPillVariant.primary,
          height: btnHeight,
          padding: const EdgeInsets.symmetric(horizontal: 13),
          enabled: enabled,
          onTap: allowTap,
        ),
        if (canSessionApprove)
          _InboxSlimPillButton(
            label: '本会话允许',
            semanticsLabel: '本会话允许，查看范围并确认',
            variant: _InboxPillVariant.tintedPrimary,
            height: btnHeight,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            enabled: enabled,
            onTap: sessionTap,
          ),
        _InboxSlimPillButton(
          label: '拒绝',
          semanticsLabel: '拒绝',
          variant: _InboxPillVariant.quietGhost,
          height: btnHeight,
          padding: const EdgeInsets.symmetric(horizontal: 11),
          enabled: enabled,
          onTap: denyTap,
        ),
      ],
    );
  }
}

enum _InboxPillVariant {
  primary,
  destructivePrimary,
  tintedPrimary,
  neutral,
  quietGhost,
}

/// Restrained Apple iOS 27 slim capsule button (`32pt` default) with uniform
/// 0.5px hairline borders on secondary/neutral variants and spring tap feedback.
class _InboxSlimPillButton extends StatelessWidget {
  const _InboxSlimPillButton({
    required this.label,
    required this.variant,
    required this.onTap,
    this.semanticsLabel,
    this.icon,
    this.trailingIcon = false,
    this.height = 32.0,
    this.padding = const EdgeInsets.symmetric(horizontal: 11),
    this.enabled = true,
  });

  final String label;
  final String? semanticsLabel;
  final _InboxPillVariant variant;
  final VoidCallback? onTap;
  final IconData? icon;
  final bool trailingIcon;
  final double height;
  final EdgeInsetsGeometry padding;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final active = enabled && onTap != null;

    final Color bg;
    final Color fg;
    final Color? rim;
    final FontWeight weight;

    switch (variant) {
      case _InboxPillVariant.primary:
        bg = active
            ? t.primary
            : t.primary.withValues(alpha: t.isDark ? 0.36 : 0.42);
        fg = active ? t.onPrimary : t.onPrimary.withValues(alpha: 0.72);
        rim = highContrast ? t.sepStrong : null;
        weight = FontWeight.w600;
      case _InboxPillVariant.destructivePrimary:
        bg = active ? t.err : t.err.withValues(alpha: 0.40);
        fg = active ? Colors.white : Colors.white.withValues(alpha: 0.75);
        rim = highContrast ? t.sepStrong : null;
        weight = FontWeight.w600;
      case _InboxPillVariant.tintedPrimary:
        bg = t.primary.withValues(
          alpha: active
              ? (t.isDark
                  ? (isSolid ? 0.22 : 0.18)
                  : (isSolid ? 0.14 : 0.11))
              : (t.isDark ? 0.09 : 0.06),
        );
        fg = active
            ? (t.isDark ? Color.lerp(t.primary, Colors.white, 0.28)! : t.primary)
            : t.text3;
        rim = highContrast ? t.primary : null;
        weight = FontWeight.w600;
      case _InboxPillVariant.neutral:
        bg = t.isDark
            ? Colors.white.withValues(
                alpha: active ? (isSolid ? 0.12 : 0.095) : 0.045,
              )
            : Colors.black.withValues(
                alpha: active ? (isSolid ? 0.075 : 0.06) : 0.03,
              );
        fg = active ? t.text2 : t.text3;
        rim = highContrast ? t.sepStrong : null;
        weight = FontWeight.w500;
      case _InboxPillVariant.quietGhost:
        bg = t.isDark
            ? Colors.white.withValues(
                alpha: active ? (isSolid ? 0.085 : 0.065) : 0.03,
              )
            : Colors.black.withValues(
                alpha: active ? (isSolid ? 0.06 : 0.048) : 0.02,
              );
        fg = active ? t.text2 : t.text3;
        rim = highContrast ? t.sepStrong : null;
        weight = FontWeight.w500;
    }

    final pill = Container(
      height: height,
      padding: padding,
      decoration: ShapeDecoration(
        color: bg,
        shape: StadiumBorder(
          side: highContrast && rim != null
              ? BorderSide(color: rim, width: 1.0)
              : BorderSide.none,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (icon != null && !trailingIcon) ...[
            Icon(icon, size: 13, color: fg),
            const SizedBox(width: 4.5),
          ],
          Text(
            label,
            maxLines: 1,
            softWrap: false,
            style: TextStyle(
              fontSize: 12.2,
              fontWeight: weight,
              letterSpacing: -0.15,
              color: fg,
            ),
          ),
          if (icon != null && trailingIcon) ...[
            const SizedBox(width: 4),
            Icon(icon, size: 12, color: fg),
          ],
        ],
      ),
    );

    return Semantics(
      label: semanticsLabel ?? label,
      button: true,
      enabled: active,
      onTap: active ? onTap : null,
      excludeSemantics: true,
      child: GrassBagSpringTap(
        enabled: active,
        haptic: true,
        pressedScale: 0.96,
        borderRadius: height * 0.5,
        enablePointerGlow: false,
        minHitHeight: 40,
        onTap: onTap ?? () {},
        child: pill,
      ),
    );
  }
}

/// Whisper-light borderless top-right disclosure link (`查看对话 ›`).
class _InboxInlineDisclosureLink extends StatelessWidget {
  const _InboxInlineDisclosureLink({
    required this.label,
    required this.onTap,
    this.semanticsLabel,
  });

  final String label;
  final String? semanticsLabel;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final fg = t.isDark
        ? Color.lerp(t.text2, Colors.white, 0.06)!.withValues(alpha: 0.78)
        : t.text3;
    return Semantics(
      label: semanticsLabel ?? label,
      button: true,
      onTap: onTap,
      excludeSemantics: true,
      child: GrassBagSpringTap(
        haptic: true,
        pressedScale: 0.94,
        borderRadius: 8,
        enablePointerGlow: false,
        minHitHeight: 36,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textScaler: MediaQuery.textScalerOf(context).clamp(
                  maxScaleFactor: 1.25,
                ),
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  letterSpacing: -0.1,
                  color: fg,
                ),
              ),
              const SizedBox(width: 2),
              Icon(
                CupertinoIcons.chevron_right,
                size: 10.5,
                color: fg.withValues(alpha: 0.8),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _InboxTypeTag extends StatelessWidget {
  const _InboxTypeTag({required this.label, required this.accent});

  final String label;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final fg = t.isDark ? Color.lerp(accent, Colors.white, 0.24)! : accent;
    final bg = accent.withValues(
      alpha: t.isDark
          ? (isSolid ? 0.18 : (ambientTier == GrassBagGlassTier.liquid ? 0.14 : 0.16))
          : (isSolid ? 0.13 : (ambientTier == GrassBagGlassTier.liquid ? 0.10 : 0.12)),
    );
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: bg,
        shape: StadiumBorder(
          side: highContrast
              ? BorderSide(color: fg, width: 0.9)
              : BorderSide.none,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2.0),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textScaler: MediaQuery.textScalerOf(context).clamp(
            maxScaleFactor: 1.25,
          ),
          style: TextStyle(
            fontSize: 10.2,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.1,
            color: fg,
          ),
        ),
      ),
    );
  }
}

class _InboxCountPill extends StatelessWidget {
  const _InboxCountPill({required this.count, required this.accent});

  final int count;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final highContrast = MediaQuery.highContrastOf(context);
    final fg = t.isDark ? Color.lerp(accent, Colors.white, 0.24)! : accent;
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: accent.withValues(
          alpha: t.isDark
              ? (isSolid ? 0.20 : (ambientTier == GrassBagGlassTier.liquid ? 0.16 : 0.18))
              : (isSolid ? 0.14 : (ambientTier == GrassBagGlassTier.liquid ? 0.11 : 0.13)),
        ),
        shape: StadiumBorder(
          side: highContrast
              ? BorderSide(color: fg, width: 0.9)
              : BorderSide.none,
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 1.5),
        child: Text(
          '$count',
          style: TextStyle(
            fontSize: 10.5,
            fontWeight: FontWeight.w600,
            fontFeatures: const [FontFeature.tabularFigures()],
            color: fg,
          ),
        ),
      ),
    );
  }
}

class _InboxSectionHeader extends StatelessWidget {
  const _InboxSectionHeader({
    required this.title,
    required this.count,
    required this.accent,
  });

  final String title;
  final int count;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Padding(
      padding: const EdgeInsets.only(left: 4, right: 4, bottom: 7),
      child: Row(
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 12.2,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.08,
              color: t.text3,
            ),
          ),
          const SizedBox(width: 6),
          _InboxCountPill(count: count, accent: accent),
        ],
      ),
    );
  }
}
