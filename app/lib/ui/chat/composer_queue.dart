import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart'
    show DragStartBehavior, PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityData;

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../common/grassbag_sheets.dart';

bool get _useAndroidPinnedQueue =>
    !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

bool _isRuntimeConnected(GrassBagAppState s) =>
    s.connectionPhase == ConnectionPhase.connected && s.activeHost.isConnectedUsable;

/// Floating Apple iOS 26/27 Liquid Glass multi-turn queue orchestration deck
/// anchored directly above the composer pill.
///
/// Controlled exclusively via generic [KernelCapabilities.turnQueueSteer]:
/// - When supported, unlocks 1-tap steer/queue orchestration, inline multi-item
///   glass list expansion across iOS/macOS/Android, optimistic pin-to-next
///   reordering with rollback protection, and lossless recall-to-draft.
/// - When unsupported (`turnQueueSteer == false`), gracefully degrades to a
///   calm read-only queue status capsule without exposing unavailable actions.
class ComposerQueueDeck extends ConsumerStatefulWidget {
  const ComposerQueueDeck({
    super.key,
    required this.queuedMessages,
    required this.lastRemovedItem,
    required this.isStreaming,
    required this.tier,
    required this.onBeforeRecall,
    this.kernelCapabilities,
    this.initialExpanded = false,
    this.initialPreviewIndex = 0,
  });

  final List<QueuedMessageItem> queuedMessages;
  final QueuedMessageItem? lastRemovedItem;
  final bool isStreaming;
  final GrassBagGlassTier tier;
  final VoidCallback onBeforeRecall;

  /// Optional capability override; defaults to the active kernel port's matrix.
  final KernelCapabilities? kernelCapabilities;

  /// Optional initial inline expansion state when 2+ items are queued and
  /// `turnQueueSteer` is supported.
  final bool initialExpanded;

  /// Optional initial 0-based preview index when 2+ items are queued in the
  /// collapsed vertical-browsable micro-strip (clamped safely to list bounds).
  final int initialPreviewIndex;

  @override
  ConsumerState<ComposerQueueDeck> createState() => _ComposerQueueDeckState();
}

class _ComposerQueueDeckState extends ConsumerState<ComposerQueueDeck>
    with SingleTickerProviderStateMixin {
  bool _paused = false;
  bool _opening = false;
  bool _inlineExpanded = false;
  Timer? _wait;
  (ChatQueueScope, String)? _previewSelection;
  ChatQueueScope? _lastPreviewScope;
  int _lastPreviewSlot = 0;
  int _lastBrowseDirection = 1;
  bool _initialPreviewSeeded = false;
  DateTime? _lastWheelBrowseAt;
  AnimationController? _deckController;
  AnimationController get _deckProgress =>
      _deckController ??= AnimationController(vsync: this);
  _QueuePreviewMove? _previewMove;
  ChatQueueScope? _dragScope;
  List<String> _dragOrder = const [];
  double _dragDistance = 0;

  // Optimistic orchestration state with scope-bound rollback protection.
  ChatQueueScope? _optimisticScope;
  List<String>? _optimisticQueueOrder;
  final Set<String> _optimisticPromotedIds = <String>{};
  final Set<String> _inFlightItemIds = <String>{};
  String? _rollbackNotice;

  bool get _reduceMotion =>
      MediaQuery.disableAnimationsOf(context) ||
      MediaQuery.accessibleNavigationOf(context);

  @override
  void initState() {
    super.initState();
    _paused = !widget.isStreaming && widget.queuedMessages.isNotEmpty;
    _inlineExpanded = widget.initialExpanded && widget.queuedMessages.length >= 2;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_previewMove != null && _reduceMotion) _discardPreviewMove();
  }

  @override
  void didUpdateWidget(covariant ComposerQueueDeck oldWidget) {
    super.didUpdateWidget(oldWidget);
    final gestureScope = _dragScope ?? _previewMove?.scope;
    if (gestureScope != null &&
        !_matchesPreviewOrder(gestureScope, _dragOrder)) {
      _dragScope = null;
      _discardPreviewMove();
    }
    if (widget.queuedMessages.length < 2 && _inlineExpanded) {
      _inlineExpanded = false;
    }
    if (!listEquals(
      oldWidget.queuedMessages.map((q) => q.id).toList(growable: false),
      widget.queuedMessages.map((q) => q.id).toList(growable: false),
    )) {
      final liveIds = widget.queuedMessages.map((q) => q.id).toSet();
      _optimisticPromotedIds.removeWhere((id) => !liveIds.contains(id));
      if (_optimisticQueueOrder != null &&
          !_optimisticQueueOrder!.every(liveIds.contains)) {
        _optimisticQueueOrder = null;
      }
    }
    if (widget.isStreaming == oldWidget.isStreaming &&
        widget.queuedMessages.isEmpty == oldWidget.queuedMessages.isEmpty) {
      return;
    }
    _wait?.cancel();
    _paused = false;
    // The runtime may briefly report idle while advancing to the next turn.
    if (!widget.isStreaming && widget.queuedMessages.isNotEmpty) {
      _wait = Timer(const Duration(milliseconds: 650), () {
        if (mounted) setState(() => _paused = true);
      });
    }
  }

  @override
  void dispose() {
    _wait?.cancel();
    _deckController?.dispose();
    super.dispose();
  }

  void _clearOptimisticForScopeMismatch(ChatQueueScope scope) {
    if (_optimisticScope != null && _optimisticScope != scope) {
      _optimisticScope = null;
      _optimisticQueueOrder = null;
      _optimisticPromotedIds.clear();
      _inFlightItemIds.clear();
      _rollbackNotice = null;
      _inlineExpanded = false;
    }
    if (_lastPreviewScope != null && _lastPreviewScope != scope) {
      _lastPreviewScope = scope;
      _lastPreviewSlot = 0;
      _previewSelection = null;
    }
  }

  Future<void> _open(ChatQueueScope scope) async {
    if (_opening || ref.read(appProvider).queueScope != scope) return;
    _opening = true;
    final beforeRecall = widget.onBeforeRecall;
    final capabilityOverride = widget.kernelCapabilities;
    try {
      await showGrassBagSheet<void>(
        context,
        title: '消息队列',
        preferredHeight: _useAndroidPinnedQueue ? 420 : 560,
        compactChrome: _useAndroidPinnedQueue,
        scrollableBody: false,
        shrinkWrapBody: true,
        bodyBuilder: (_) => _QueueSheet(
          scope: scope,
          beforeRecall: beforeRecall,
          kernelCapabilities: capabilityOverride,
        ),
      );
    } finally {
      _opening = false;
    }
  }

  void _toggleInlineExpanded(ChatQueueScope scope, int count) {
    if (count < 2) return;
    if (ref.read(appProvider).queueScope != scope) return;
    unawaited(HapticFeedback.selectionClick());
    setState(() {
      _rollbackNotice = null;
      _inlineExpanded = !_inlineExpanded;
    });
  }

  List<QueuedMessageItem> _effectiveOrderedItems(
    ChatQueueScope scope,
    List<QueuedMessageItem> items,
  ) {
    final activeOptimistic = _optimisticScope == scope;
    final steers = <QueuedMessageItem>[];
    final waiting = <QueuedMessageItem>[];
    for (final item in items) {
      final promoted = activeOptimistic && _optimisticPromotedIds.contains(item.id);
      if (item.mode == 'steer' || promoted) {
        steers.add(promoted && item.mode != 'steer' ? item.copyWith(mode: 'steer') : item);
      } else {
        waiting.add(item);
      }
    }
    if (activeOptimistic && _optimisticQueueOrder != null && waiting.length >= 2) {
      final byId = {for (final item in waiting) item.id: item};
      final reordered = <QueuedMessageItem>[];
      for (final id in _optimisticQueueOrder!) {
        final match = byId.remove(id);
        if (match != null) reordered.add(match);
      }
      reordered.addAll(byId.values);
      return [...steers, ...reordered];
    }
    return [...steers, ...waiting];
  }

  Future<void> _handleModeBadgeTap(
    ChatQueueScope scope,
    QueuedMessageItem item, {
    required bool online,
    required bool running,
    required GrassBagController ctrl,
  }) async {
    if (!online || item.syncPending || _inFlightItemIds.contains(item.id)) return;
    if (ref.read(appProvider).queueScope != scope) return;

    final effectiveSteer = item.mode == 'steer' ||
        (_optimisticScope == scope && _optimisticPromotedIds.contains(item.id));
    unawaited(HapticFeedback.selectionClick());

    if (!effectiveSteer) {
      if (!running) {
        setState(() {
          _rollbackNotice = '当前回复未运行，发送新消息后将按序执行';
        });
        return;
      }
      setState(() {
        _optimisticScope = scope;
        _optimisticPromotedIds.add(item.id);
        _inFlightItemIds.add(item.id);
        _rollbackNotice = null;
      });
      var accepted = false;
      try {
        accepted = await ctrl.promoteQueuedMessage(item.id);
      } finally {
        if (mounted) {
          final stillSameScope = ref.read(appProvider).queueScope == scope;
          setState(() {
            _inFlightItemIds.remove(item.id);
            _optimisticPromotedIds.remove(item.id);
            if (stillSameScope && !accepted) {
              _rollbackNotice = '未能切换为插话，已保持原排队顺序';
            }
          });
        }
      }
    } else {
      // Already scheduled as steer; switch next-message default mode to queue
      // and surface calm feedback without faking an unsupported server demote.
      unawaited(ctrl.setBusyEnterMode('queue'));
      if (mounted) {
        setState(() {
          _rollbackNotice = '该条已设为本轮插话，新消息默认恢复排队';
        });
      }
    }
  }

  Future<void> _handlePinToNext(
    ChatQueueScope scope,
    QueuedMessageItem item, {
    required List<String> expectedQueueOrder,
    required GrassBagController ctrl,
  }) async {
    if (item.syncPending || _inFlightItemIds.contains(item.id)) return;
    if (expectedQueueOrder.indexOf(item.id) < 1) return;
    if (ref.read(appProvider).queueScope != scope) return;

    unawaited(HapticFeedback.selectionClick());
    final optimisticOrder = <String>[
      item.id,
      for (final id in expectedQueueOrder)
        if (id != item.id) id,
    ];
    setState(() {
      _optimisticScope = scope;
      _optimisticQueueOrder = optimisticOrder;
      _inFlightItemIds.add(item.id);
      _rollbackNotice = null;
    });

    var accepted = false;
    try {
      accepted = await ctrl.moveQueuedTurnFirst(
        item.id,
        expected: expectedQueueOrder,
      );
    } finally {
      if (mounted) {
        final stillSameScope = ref.read(appProvider).queueScope == scope;
        setState(() {
          _inFlightItemIds.remove(item.id);
          _optimisticQueueOrder = null;
          if (stillSameScope && !accepted) {
            _rollbackNotice = '置顶未获主机确认，已自动回滚原顺序';
          }
        });
      }
    }
  }

  Future<void> _handleRecallItem(
    ChatQueueScope scope,
    QueuedMessageItem item,
    GrassBagController ctrl, {
    bool requireSingle = false,
  }) async {
    if (_inFlightItemIds.contains(item.id)) return;
    final live = ref.read(appProvider);
    if (live.queueScope != scope || !_isRuntimeConnected(live) || live.isStopping) {
      return;
    }
    if (requireSingle &&
        (live.queuedMessages.length != 1 || live.queuedMessages.first != item)) {
      return;
    }
    if (item.syncPending || item.hasRemoteOnlyAttachments) return;
    unawaited(HapticFeedback.lightImpact());
    widget.onBeforeRecall();
    setState(() {
      _inFlightItemIds.add(item.id);
      _rollbackNotice = null;
    });
    try {
      await ctrl.recallQueuedMessage(item.id);
    } finally {
      if (mounted) {
        setState(() => _inFlightItemIds.remove(item.id));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.queuedMessages;
    final removed = widget.lastRemovedItem;
    if (items.isEmpty && removed == null) return const SizedBox.shrink();

    final (scope, online, stopping, kernelCaps) = ref.watch(
      appProvider.select(
        (s) => (
          s.queueScope,
          _isRuntimeConnected(s),
          s.isStopping,
          s.kernel.capabilities,
        ),
      ),
    );
    _clearOptimisticForScopeMismatch(scope);

    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final supportsTurnQueueSteer =
        (widget.kernelCapabilities ?? kernelCaps).turnQueueSteer;

    if (!supportsTurnQueueSteer) {
      return _buildReadOnlyDegradedBar(
        context: context,
        scope: scope,
        items: items,
        removed: removed,
        online: online,
        stopping: stopping,
        t: t,
        ctrl: ctrl,
      );
    }

    final ordered = _effectiveOrderedItems(scope, items);
    if (!_initialPreviewSeeded &&
        widget.initialPreviewIndex > 0 &&
        ordered.length >= 2) {
      _initialPreviewSeeded = true;
      final clamped = widget.initialPreviewIndex.clamp(0, ordered.length - 1);
      _lastPreviewScope = scope;
      _lastPreviewSlot = clamped;
      _previewSelection = (scope, ordered[clamped].id);
    }
    if (_previewSelection case (final savedScope, final id)) {
      if (savedScope != scope) {
        _previewSelection = null;
        _lastPreviewSlot = 0;
      } else if (ordered.isEmpty) {
        _previewSelection = null;
        _lastPreviewSlot = 0;
      } else if (!ordered.any((item) => item.id == id)) {
        final clamped = _lastPreviewSlot.clamp(0, ordered.length - 1);
        _lastPreviewScope = scope;
        _lastPreviewSlot = clamped;
        _previewSelection = (scope, ordered[clamped].id);
      }
    }

    final showExpanded = _inlineExpanded && ordered.length >= 2;
    final running = widget.isStreaming && !stopping;
    final animDuration = _reduceMotion
        ? Duration.zero
        : const Duration(milliseconds: 220);

    Widget body;
    if (showExpanded) {
      body = _buildExpandedOrchestrationDeck(
        context: context,
        scope: scope,
        ordered: ordered,
        rawItems: items,
        removed: removed,
        online: online,
        running: running,
        stopping: stopping,
        t: t,
        ctrl: ctrl,
      );
    } else {
      body = _buildCollapsedCapsule(
        context: context,
        scope: scope,
        ordered: ordered,
        rawItems: items,
        removed: removed,
        online: online,
        running: running,
        stopping: stopping,
        t: t,
        ctrl: ctrl,
      );
    }

    final isSlimFloating = !showExpanded && !_useAndroidPinnedQueue;
    return Padding(
      padding: isSlimFloating
          ? const EdgeInsets.fromLTRB(10, 0, 10, 6)
          : EdgeInsets.fromLTRB(4, 0, 4, _useAndroidPinnedQueue ? 7 : 8),
      child: KeyedSubtree(
        key: const ValueKey('composer-queue-deck'),
        child: _reduceMotion
            ? body
            : AnimatedSize(
                duration: animDuration,
                curve: Curves.easeOutCubic,
                alignment: Alignment.bottomCenter,
                child: body,
              ),
      ),
    );
  }

  /// Calm, restrained single-line read-only floating micro-strip rendered when
  /// the active kernel does not advertise `KernelCapabilities.turnQueueSteer`.
  /// Still allows safe read-only vertical browsing when 2+ items are queued,
  /// without exposing any unsupported mutation controls.
  Widget _buildReadOnlyDegradedBar({
    required BuildContext context,
    required ChatQueueScope scope,
    required List<QueuedMessageItem> items,
    required QueuedMessageItem? removed,
    required bool online,
    required bool stopping,
    required GrassBagTokens t,
    required GrassBagController ctrl,
  }) {
    final ordered = _previewOrder(items);
    if (!_initialPreviewSeeded &&
        widget.initialPreviewIndex > 0 &&
        ordered.length >= 2) {
      _initialPreviewSeeded = true;
      final clamped = widget.initialPreviewIndex.clamp(0, ordered.length - 1);
      _lastPreviewScope = scope;
      _lastPreviewSlot = clamped;
      _previewSelection = (scope, ordered[clamped].id);
    }
    if (_previewSelection case (final savedScope, final id)) {
      if (savedScope != scope || ordered.isEmpty) {
        _previewSelection = null;
        _lastPreviewSlot = 0;
      } else if (!ordered.any((item) => item.id == id)) {
        final clamped = _lastPreviewSlot.clamp(0, ordered.length - 1);
        _lastPreviewScope = scope;
        _lastPreviewSlot = clamped;
        _previewSelection = (scope, ordered[clamped].id);
      }
    }

    final slot = ordered.isEmpty ? 0 : _index(ordered, scope);
    final selected = ordered.isEmpty ? null : ordered[slot];
    final count = ordered.length;
    final canBrowse = count > 1;
    final syncing = selected?.syncPending == true;
    final statusLabel = switch (selected) {
      null => '已移出队列',
      _ when !online => '等待连接',
      _ when syncing => '正在同步',
      _ when stopping => '正在停止',
      _ => '排队待发',
    };
    final text = (selected ?? removed!).cleanDisplayText;

    Widget buildReadOnlyCard(QueuedMessageItem? row, int itemSlot) {
      final rowText = (row ?? removed!).cleanDisplayText;
      return _FloatingLiquidGlassFrame(
        tier: widget.tier,
        isPill: true,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 37),
          child: Padding(
            padding: EdgeInsetsDirectional.fromSTEB(
              canBrowse ? 8 : 13,
              0,
              13,
              0,
            ),
            child: Row(
              children: [
                if (canBrowse) ...[
                  _SlimTapRegion(
                    key: const ValueKey('queue-preview-cycle'),
                    label: '查看下一条待发消息，不发送',
                    tooltip: '上下切换查看 · 仅只读',
                    onTap: () => _browse(scope, 1),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 8,
                      ),
                      child: _SlimTickRail(
                        count: count,
                        index: itemSlot,
                        color: t.text2,
                        muted: t.sep,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                ],
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: !online ? t.warn : t.text3.withValues(alpha: 0.72),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  statusLabel,
                  style: TextStyle(
                    color: t.text2,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    height: 1.2,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Text(
                    '·',
                    style: TextStyle(
                      color: t.text3.withValues(alpha: 0.55),
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 9),
                    child: Text(
                      rowText,
                      key: identical(row, selected)
                          ? const ValueKey('queue-preview-selected')
                          : null,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: t.text,
                        fontSize: 13,
                        fontWeight: FontWeight.w400,
                        height: 1.25,
                      ),
                    ),
                  ),
                ),
                if (count > 1) ...[
                  const SizedBox(width: 8),
                  Text(
                    '${itemSlot + 1}/$count',
                    textDirection: TextDirection.ltr,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: t.text3,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ] else if (removed != null) ...[
                  const SizedBox(width: 8),
                  _QueueCompactAction(
                    key: const ValueKey('queue-restore-draft'),
                    label: '将刚移出的消息恢复到输入框，不会发送',
                    onTap: () {
                      if (ref.read(appProvider).queueScope != scope) return;
                      widget.onBeforeRecall();
                      ctrl.restoreRemovedQueueDraft(removed.id);
                    },
                    child: Text(
                      '恢复草稿',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: t.primary,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    }

    Widget surface = buildReadOnlyCard(selected, slot);
    if (canBrowse) {
      surface = _wrapVerticalBrowseGesture(
        scope: scope,
        ordered: ordered,
        child: surface,
        slideBuilder: (fromRow, fromIdx, toRow, toIdx) => (
          buildReadOnlyCard(fromRow, fromIdx),
          buildReadOnlyCard(toRow, toIdx),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
      child: KeyedSubtree(
        key: const ValueKey('composer-queue-deck'),
        child: Semantics(
          key: const ValueKey('queue-readonly-degraded'),
          label:
              '$statusLabel，$text${count > 1 ? '，第 ${slot + 1} 条，共 $count 条' : ''}',
          child: surface,
        ),
      ),
    );
  }

  /// Unified single-layer Apple Liquid Glass capsule bar for collapsed state
  /// (1 queued item or collapsed 2+ items). Preserves Android vertical-drag
  /// preview gestures and slide-card transitions seamlessly.
  Widget _buildCollapsedCapsule({
    required BuildContext context,
    required ChatQueueScope scope,
    required List<QueuedMessageItem> ordered,
    required List<QueuedMessageItem> rawItems,
    required QueuedMessageItem? removed,
    required bool online,
    required bool running,
    required bool stopping,
    required GrassBagTokens t,
    required GrassBagController ctrl,
  }) {
    final index = _index(ordered, scope);
    final selected = ordered.isEmpty ? null : ordered[index];
    final count = ordered.length;
    final canBrowse = count > 1;

    String captionFor(QueuedMessageItem? row, {required bool slim}) {
      final syncing = row?.syncPending == true ||
          (_paused && rawItems.any((q) => q.syncPending));
      if (slim) {
        return switch (row) {
          null => '已移出',
          _ when !online => '等待连接',
          _ when syncing => '正在同步',
          _ when stopping => '正在停止',
          _ when _paused => '已暂停',
          _ when row.mode == 'steer' => '插话',
          _ => '本轮后',
        };
      }
      return switch (row) {
        null => '已移出队列',
        _ when !online => '等待重新连接',
        _ when syncing => '正在同步',
        _ when stopping => '正在停止',
        _ when _paused => '已暂停 · 发新消息继续',
        _ when row.mode == 'steer' => '插话 · 本轮',
        _ => '待发送 · 本轮后',
      };
    }

    Widget buildCard(
      QueuedMessageItem? row,
      int slot, {
      required bool forSlideTransition,
    }) {
      final isSlimMode = !_useAndroidPinnedQueue;
      final label = captionFor(row, slim: isSlimMode);
      final semanticCaption = captionFor(row, slim: false);
      final text = (row ?? removed!).cleanDisplayText;
      final isSteer = row?.mode == 'steer';
      final syncing = row?.syncPending == true ||
          (_paused && rawItems.any((q) => q.syncPending));
      final isWarnTone = !online || _paused || isSteer;
      final accent = isWarnTone ? t.warn : t.primary;
      final canTapMode = !forSlideTransition &&
          row != null &&
          online &&
          !stopping &&
          !syncing &&
          !_paused;
      final statusColor = row == null ? t.text2 : accent;

      final canRecallSingle = removed == null &&
          online &&
          !stopping &&
          count == 1 &&
          row != null &&
          !row.syncPending &&
          !row.hasRemoteOnlyAttachments;

      // Slim, zero-box-in-box native Apple iOS 27 floating micro-strip (36-38pt)
      // with cross-platform vertical browse rail, live mode indicator, direct
      // recall of the viewed item, and compact `1/3 ⌄` expand toggle.
      if (isSlimMode) {
        final modeBusy = row != null && _inFlightItemIds.contains(row.id);
        final canRecallViewed = removed == null &&
            online &&
            !stopping &&
            row != null &&
            !row.syncPending &&
            !row.hasRemoteOnlyAttachments;

        final statusLead = _InlineModeTrigger(
          key: !forSlideTransition && row != null
              ? ValueKey('queue-mode-pill-${row.id}')
              : null,
          label: label,
          color: statusColor,
          showBolt: isSteer && online && !syncing && !stopping && !_paused,
          showCheck: row == null,
          busy: modeBusy,
          tooltip: canTapMode
              ? (isSteer ? '本轮插话 · 轻点恢复新消息排队' : '轻点切换为本轮插话')
              : null,
          onTap: canTapMode
              ? () => unawaited(
                    _handleModeBadgeTap(
                      scope,
                      row,
                      online: online,
                      running: running,
                      ctrl: ctrl,
                    ),
                  )
              : null,
        );

        Widget previewRow = Row(
          children: [
            statusLead,
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Text(
                '·',
                style: TextStyle(
                  color: t.text3.withValues(alpha: 0.55),
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            Expanded(
              child: row == null
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 9),
                      child: Text(
                        text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: t.text,
                          fontSize: 13,
                          fontWeight: FontWeight.w400,
                          height: 1.25,
                        ),
                      ),
                    )
                  : _SlimTapRegion(
                      key: forSlideTransition
                          ? null
                          : const ValueKey('queue-collapse-toggle'),
                      label:
                          '查看消息队列，$semanticCaption${canBrowse ? '，第 ${slot + 1} 条，共 $count 条' : ''}，$text',
                      customActions: canBrowse && !forSlideTransition
                          ? {
                              const CustomSemanticsAction(label: '查看上一条待发消息'):
                                  () => _browse(scope, -1),
                              const CustomSemanticsAction(label: '查看下一条待发消息'):
                                  () => _browse(scope, 1),
                            }
                          : null,
                      onTap: forSlideTransition ? null : () => _open(scope),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 9),
                        child: Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: Text(
                            text,
                            key: identical(row, selected)
                                ? const ValueKey('queue-preview-selected')
                                : null,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: t.text,
                              fontSize: 13,
                              fontWeight: FontWeight.w400,
                              height: 1.25,
                            ),
                          ),
                        ),
                      ),
                    ),
            ),
          ],
        );

        if (!forSlideTransition && canBrowse && !_reduceMotion && row != null) {
          final dir = _lastBrowseDirection;
          previewRow = TweenAnimationBuilder<double>(
            key: ValueKey('queue-slim-step-${row.id}-$slot'),
            tween: Tween<double>(begin: 1.0, end: 0.0),
            duration: const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
            builder: (context, progress, child) => Transform.translate(
              offset: Offset(0, dir * progress * 5.0),
              child: Opacity(
                opacity: (1.0 - progress * 0.45).clamp(0.0, 1.0),
                child: child,
              ),
            ),
            child: previewRow,
          );
        }

        final slimContent = ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 37),
          child: Padding(
            padding: EdgeInsetsDirectional.fromSTEB(
              canBrowse ? 7 : 12,
              0,
              6,
              0,
            ),
            child: Row(
              children: [
                if (canBrowse) ...[
                  _SlimTapRegion(
                    key: forSlideTransition
                        ? null
                        : const ValueKey('queue-preview-cycle'),
                    label: '查看下一条待发消息，不发送',
                    tooltip: '上下滑动或轻点切换查看',
                    onTap: forSlideTransition ? null : () => _browse(scope, 1),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 5,
                        vertical: 8,
                      ),
                      child: _SlimTickRail(
                        count: count,
                        index: slot,
                        color: accent,
                        muted: t.sep,
                      ),
                    ),
                  ),
                  const SizedBox(width: 3),
                ],
                Expanded(child: previewRow),
                if (removed != null)
                  _SlimTapRegion(
                    key: forSlideTransition
                        ? null
                        : const ValueKey('queue-restore-draft'),
                    label: '将刚移出的消息恢复到输入框，不会发送',
                    tooltip: '恢复草稿 · 不发送',
                    onTap: forSlideTransition
                        ? null
                        : () {
                            if (ref.read(appProvider).queueScope != scope) return;
                            widget.onBeforeRecall();
                            ctrl.restoreRemovedQueueDraft(removed.id);
                          },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 8,
                      ),
                      child: Text(
                        '恢复草稿',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: t.primary,
                        ),
                      ),
                    ),
                  )
                else if (canRecallViewed)
                  _SlimTapRegion(
                    key: forSlideTransition
                        ? null
                        : (count == 1
                            ? const ValueKey('queue-recall-next')
                            : const ValueKey('queue-recall-selected')),
                    label: count == 1
                        ? '撤回到输入框，不会发送'
                        : '将当前查看的第 ${slot + 1} 条撤回到输入框，不会发送',
                    tooltip: '撤回到输入框 · 不发送',
                    onTap: forSlideTransition
                        ? null
                        : () => unawaited(
                              _handleRecallItem(
                                scope,
                                row,
                                ctrl,
                                requireSingle: count == 1,
                              ),
                            ),
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: count == 1 ? 9 : 6,
                        vertical: 9,
                      ),
                      child: Icon(
                        CupertinoIcons.arrow_uturn_left,
                        size: count == 1 ? 14.5 : 13.5,
                        color: t.text2,
                      ),
                    ),
                  ),
                if (count >= 2 && row != null)
                  _SlimTapRegion(
                    key: forSlideTransition
                        ? null
                        : const ValueKey('queue-inline-expand-toggle'),
                    label: '展开队列编排，当前第 ${slot + 1} 条，共 $count 条消息',
                    tooltip: '展开队列编排',
                    onTap: forSlideTransition
                        ? null
                        : () => _toggleInlineExpanded(scope, count),
                    child: Padding(
                      padding: const EdgeInsetsDirectional.fromSTEB(
                        5,
                        8,
                        7,
                        8,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '${slot + 1}/$count',
                            textDirection: TextDirection.ltr,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: t.text2,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                          const SizedBox(width: 2.5),
                          Icon(
                            CupertinoIcons.chevron_down,
                            size: 11,
                            color: t.text2,
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );

        return _FloatingLiquidGlassFrame(
          tier: widget.tier,
          isPill: _rollbackNotice == null,
          borderRadius: 19,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              slimContent,
              if (_rollbackNotice != null)
                _InlineNoticeStrip(
                  message: _rollbackNotice!,
                  onDismiss: () => setState(() => _rollbackNotice = null),
                ),
            ],
          ),
        );
      }

      // Android pinned preview deck (preserves 48dp touch targets, vertical
      // browse rail, and slide transition invariants without nested pill boxes).
      final cardContent = LayoutBuilder(
        builder: (context, constraints) {
          final previewWidget = Padding(
            padding: EdgeInsetsDirectional.fromSTEB(
              canBrowse ? 2 : 12,
              7,
              4,
              7,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    if (isSteer && online && !syncing && !stopping && !_paused)
                      Padding(
                        padding: const EdgeInsetsDirectional.only(end: 4),
                        child: Icon(
                          CupertinoIcons.bolt_fill,
                          size: 10.5,
                          color: statusColor,
                        ),
                      )
                    else
                      Container(
                        width: 5.5,
                        height: 5.5,
                        margin: const EdgeInsetsDirectional.only(end: 5.5),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: statusColor,
                        ),
                      ),
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: statusColor,
                          fontSize: 11.5,
                          height: 1.25,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (canBrowse) ...[
                      const SizedBox(width: 7),
                      Text(
                        '${slot + 1} / $count',
                        textDirection: TextDirection.ltr,
                        style: TextStyle(
                          color: t.text3,
                          fontSize: 11.5,
                          height: 1.25,
                          fontWeight: FontWeight.w500,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 2.5),
                Text(
                  text,
                  key: identical(row, selected)
                      ? const ValueKey('queue-preview-selected')
                      : null,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: t.text,
                    fontSize: 13.8,
                    fontWeight: FontWeight.w400,
                    height: 1.3,
                  ),
                ),
              ],
            ),
          );

          return Row(
            children: [
              if (canBrowse)
                _QueueButton(
                  key: forSlideTransition
                      ? null
                      : const ValueKey('queue-preview-cycle'),
                  label: '查看下一条待发消息，不发送',
                  tooltip: '切换预览 · 仅查看',
                  onTap: forSlideTransition ? null : () => _browse(scope, 1),
                  child: _QueueTickRail(
                    count: count,
                    index: slot,
                    color: accent,
                    muted: t.sep,
                  ),
                ),
              Expanded(
                child: row == null
                    ? previewWidget
                    : _QueueButton(
                        key: forSlideTransition
                            ? null
                            : const ValueKey('queue-collapse-toggle'),
                        label:
                            '查看消息队列，$label${canBrowse ? '，第 ${slot + 1} 条，共 $count 条' : count > 1 ? '，共 $count 条' : ''}，$text',
                        customActions: canBrowse
                            ? {
                                const CustomSemanticsAction(label: '查看上一条待发消息'):
                                    () => _browse(scope, -1),
                                const CustomSemanticsAction(label: '查看下一条待发消息'):
                                    () => _browse(scope, 1),
                              }
                            : null,
                        onTap: forSlideTransition ? null : () => _open(scope),
                        child: previewWidget,
                      ),
              ),
              if (removed != null)
                _QueueButton(
                  key: forSlideTransition
                      ? null
                      : const ValueKey('queue-restore-draft'),
                  label: '将刚移出的消息恢复到输入框，不会发送',
                  tooltip: '恢复草稿 · 不发送',
                  onTap: forSlideTransition
                      ? null
                      : () {
                          if (ref.read(appProvider).queueScope != scope) return;
                          widget.onBeforeRecall();
                          ctrl.restoreRemovedQueueDraft(removed.id);
                        },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    child: Text(
                      '恢复草稿',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: t.primary,
                      ),
                    ),
                  ),
                )
              else if (canRecallSingle)
                _QueueButton(
                  key: forSlideTransition
                      ? null
                      : const ValueKey('queue-recall-next'),
                  label: '撤回到输入框，不会发送',
                  tooltip: '撤回到输入框 · 不发送',
                  onTap: forSlideTransition
                      ? null
                      : () => unawaited(
                            _handleRecallItem(
                              scope,
                              row,
                              ctrl,
                              requireSingle: true,
                            ),
                          ),
                  child: Icon(
                    CupertinoIcons.arrow_uturn_left,
                    color: t.text2,
                    size: 17,
                  ),
                ),
              if (row != null) ...[
                if (count >= 2 && constraints.maxWidth >= 350)
                  _QueueButton(
                    key: forSlideTransition
                        ? null
                        : const ValueKey('queue-inline-expand-toggle'),
                    label: '展开队列编排，共 $count 条消息',
                    tooltip: '展开队列编排',
                    onTap: forSlideTransition
                        ? null
                        : () => _toggleInlineExpanded(scope, count),
                    child: Icon(
                      CupertinoIcons.chevron_down,
                      size: 15,
                      color: t.text2,
                    ),
                  ),
                _QueueButton(
                  key: forSlideTransition
                      ? null
                      : const ValueKey('queue-open-all'),
                  label: '展开全部待发消息',
                  tooltip: '查看全部待发消息',
                  onTap: forSlideTransition ? null : () => _open(scope),
                  child: Icon(
                    CupertinoIcons.list_bullet,
                    color: t.text2,
                    size: 18,
                  ),
                ),
              ],
            ],
          );
        },
      );

      if (forSlideTransition) {
        return GrassBagGlass(
          tier: widget.tier,
          borderRadius: 19,
          useCardQuality: false,
          interactiveGlow: false,
          child: cardContent,
        );
      }

      return _FloatingLiquidGlassFrame(
        tier: widget.tier,
        borderRadius: 19,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            cardContent,
            if (_rollbackNotice != null)
              _InlineNoticeStrip(
                message: _rollbackNotice!,
                onDismiss: () => setState(() => _rollbackNotice = null),
              ),
          ],
        ),
      );
    }

    final surface = buildCard(selected, index, forSlideTransition: false);
    if (!canBrowse) return surface;
    return _wrapVerticalBrowseGesture(
      scope: scope,
      ordered: ordered,
      child: surface,
      slideBuilder: (fromRow, fromIdx, toRow, toIdx) => (
        buildCard(fromRow, fromIdx, forSlideTransition: true),
        buildCard(toRow, toIdx, forSlideTransition: true),
      ),
    );
  }

  Widget _wrapVerticalBrowseGesture({
    required ChatQueueScope scope,
    required List<QueuedMessageItem> ordered,
    required Widget child,
    required (Widget, Widget) Function(
      QueuedMessageItem fromRow,
      int fromIdx,
      QueuedMessageItem toRow,
      int toIdx,
    ) slideBuilder,
  }) {
    final move = _previewMove;
    Widget surface = child;
    if (move != null &&
        move.scope == scope &&
        !_reduceMotion &&
        listEquals(
          move.order,
          ordered.map((item) => item.id).toList(growable: false),
        )) {
      final oldIndex = move.order.indexOf(move.from);
      final newIndex = move.order.indexOf(move.to);
      if (oldIndex >= 0 && newIndex >= 0) {
        final (previous, next) = slideBuilder(
          ordered[oldIndex],
          oldIndex,
          ordered[newIndex],
          newIndex,
        );
        surface = ExcludeSemantics(
          child: IgnorePointer(
            child: ClipRect(
              child: AnimatedBuilder(
                animation: _deckProgress,
                builder: (context, _) {
                  final f = _deckProgress.value;
                  final gap = 0.10 * f * (1 - f) * 4;
                  return Stack(
                    fit: StackFit.passthrough,
                    children: [
                      if (f > 0.001)
                        FractionalTranslation(
                          key: const ValueKey('queue-preview-slide-to'),
                          translation:
                              Offset(0, move.direction * (1 - f + gap)),
                          child: Transform.scale(
                            scale: 1 - 0.035 * (1 - f),
                            child: next,
                          ),
                        ),
                      if (f < 0.999)
                        FractionalTranslation(
                          key: const ValueKey('queue-preview-slide-from'),
                          translation: Offset(0, -move.direction * f),
                          child: Transform.scale(
                            scale: 1 - 0.020 * f,
                            child: previous,
                          ),
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
      }
    }

    return Listener(
      onPointerCancel: (_) => _endPreviewDrag(),
      onPointerSignal: (event) {
        if (event is PointerScrollEvent && event.scrollDelta.dy.abs() >= 6) {
          final now = DateTime.now();
          if (_lastWheelBrowseAt != null &&
              now.difference(_lastWheelBrowseAt!).inMilliseconds < 220) {
            return;
          }
          _lastWheelBrowseAt = now;
          _browse(scope, event.scrollDelta.dy > 0 ? 1 : -1);
        }
      },
      child: GestureDetector(
        key: const ValueKey('queue-preview-vertical'),
        behavior: HitTestBehavior.opaque,
        dragStartBehavior: DragStartBehavior.down,
        excludeFromSemantics: true,
        onVerticalDragStart: (_) => _beginPreviewDrag(scope, ordered),
        onVerticalDragUpdate: _updatePreviewDrag,
        onVerticalDragCancel: _endPreviewDrag,
        onVerticalDragEnd: _endPreviewDrag,
        child: surface,
      ),
    );
  }

  /// Unified cross-platform expanded Apple Liquid Glass orchestration list
  /// for 2+ queued messages (iOS / macOS / Android).
  Widget _buildExpandedOrchestrationDeck({
    required BuildContext context,
    required ChatQueueScope scope,
    required List<QueuedMessageItem> ordered,
    required List<QueuedMessageItem> rawItems,
    required QueuedMessageItem? removed,
    required bool online,
    required bool running,
    required bool stopping,
    required GrassBagTokens t,
    required GrassBagController ctrl,
  }) {
    final steerCount = ordered.where((q) => q.mode == 'steer').length;
    final queueCount = ordered.length - steerCount;
    final rawQueueOrder = rawItems
        .where((q) => q.mode == 'queue')
        .map((q) => q.id)
        .toList(growable: false);
    final effectiveQueueIds = ordered
        .where((q) => q.mode != 'steer')
        .map((q) => q.id)
        .toList(growable: false);
    final canMove = ctrl.canMoveQueuedTurn;
    final accent = steerCount > 0 ? t.warn : t.primary;
    final summaryText = steerCount > 0 && queueCount > 0
        ? '插话 $steerCount · 排队 $queueCount'
        : steerCount > 0
            ? '插话 $steerCount 条'
            : '排队 $queueCount 条';

    return _FloatingLiquidGlassFrame(
      tier: widget.tier,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final isVeryNarrow = constraints.maxWidth < 340 ||
              MediaQuery.textScalerOf(context).scale(14) > 17.5;

          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Header bar
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(14, 8, 8, 7),
                child: Row(
                  children: [
                    Container(
                      width: 6.5,
                      height: 6.5,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: !online || _paused ? t.warn : accent,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Row(
                        children: [
                          Text(
                            '待发编排',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: t.text,
                              letterSpacing: 0.1,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              summaryText,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w500,
                                color: steerCount > 0 ? t.warn : t.text2,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    _QueueCompactAction(
                      key: const ValueKey('queue-collapse-toggle'),
                      label: '打开完整消息队列面板',
                      tooltip: '更多管理操作',
                      onTap: () => _open(scope),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 4,
                        ),
                        child: Icon(
                          CupertinoIcons.ellipsis,
                          color: t.text2,
                          size: 16,
                        ),
                      ),
                    ),
                    const SizedBox(width: 2),
                    _QueueCompactAction(
                      key: const ValueKey('queue-inline-expand-toggle'),
                      label: '收起队列编排',
                      tooltip: '收起',
                      onTap: () => _toggleInlineExpanded(scope, ordered.length),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 4,
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '收起',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                                color: t.text2,
                              ),
                            ),
                            const SizedBox(width: 2.5),
                            Icon(
                              CupertinoIcons.chevron_up,
                              size: 11.5,
                              color: t.text2,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (_rollbackNotice != null)
                _InlineNoticeStrip(
                  message: _rollbackNotice!,
                  onDismiss: () => setState(() => _rollbackNotice = null),
                ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Container(
                  height: 0.5,
                  color: t.sep.withValues(alpha: t.isDark ? 0.36 : 0.48),
                ),
              ),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 236),
                child: SingleChildScrollView(
                  key: const ValueKey('queue-inline-list'),
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  physics: const BouncingScrollPhysics(),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = 0; i < ordered.length; i++) ...[
                        _buildOrchestrationRow(
                          context: context,
                          scope: scope,
                          item: ordered[i],
                          index: i,
                          effectiveQueueIndex: effectiveQueueIds.indexOf(ordered[i].id),
                          rawQueueOrder: rawQueueOrder,
                          online: online,
                          running: running,
                          stopping: stopping,
                          canMove: canMove,
                          isVeryNarrow: isVeryNarrow,
                          t: t,
                          ctrl: ctrl,
                        ),
                        if (i + 1 < ordered.length && ordered[i].mode != 'steer')
                          Padding(
                            padding: const EdgeInsetsDirectional.only(
                              start: 42,
                              end: 14,
                            ),
                            child: Container(
                              height: 0.5,
                              color: t.sep.withValues(
                                alpha: t.isDark ? 0.28 : 0.42,
                              ),
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
              ),
              if (removed != null) ...[
                Container(
                  height: 0.5,
                  color: t.sep.withValues(alpha: t.isDark ? 0.7 : 0.8),
                ),
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(14, 4, 8, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '已移出 1 条消息',
                          style: TextStyle(fontSize: 12, color: t.text2),
                        ),
                      ),
                      _QueueCompactAction(
                        key: const ValueKey('queue-restore-draft'),
                        label: '将刚移出的消息恢复到输入框，不会发送',
                        onTap: () {
                          if (ref.read(appProvider).queueScope != scope) return;
                          widget.onBeforeRecall();
                          ctrl.restoreRemovedQueueDraft(removed.id);
                        },
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          child: Text(
                            '恢复草稿',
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
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _buildOrchestrationRow({
    required BuildContext context,
    required ChatQueueScope scope,
    required QueuedMessageItem item,
    required int index,
    required int effectiveQueueIndex,
    required List<String> rawQueueOrder,
    required bool online,
    required bool running,
    required bool stopping,
    required bool canMove,
    required bool isVeryNarrow,
    required GrassBagTokens t,
    required GrassBagController ctrl,
  }) {
    final isSteer = item.mode == 'steer';
    final isNextQueue = !isSteer && effectiveQueueIndex == 0;
    final enabled = online && !stopping && !item.syncPending;
    final busy = _inFlightItemIds.contains(item.id);
    final canPinNext = enabled &&
        running &&
        !isSteer &&
        canMove &&
        effectiveQueueIndex > 0 &&
        rawQueueOrder.indexOf(item.id) > 0;
    final canRecall = enabled && !item.hasRemoteOnlyAttachments;
    final attachmentCount =
        item.attachments.isNotEmpty ? item.attachments.length : item.attachmentCount;
    final metaParts = <String>[
      if (item.syncPending) '同步中',
      if (item.hasQuote) item.quoteSourceLabel ?? '引用回复',
      if (attachmentCount > 0) '$attachmentCount 个附件',
      if (item.references.isNotEmpty) '${item.references.length} 个引用',
    ];

    final badgeColor = isSteer ? t.warn : t.primary;
    final rowWash = isSteer
        ? t.warn.withValues(alpha: t.isDark ? 0.085 : 0.055)
        : Colors.transparent;

    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final numFg = isSteer
        ? t.warn
        : (isNextQueue ? t.primary : (highContrast ? t.text : t.text3));
    final numBg = isSteer
        ? t.warn.withValues(
            alpha: t.isDark
                ? (highContrast ? 0.22 : 0.16)
                : (highContrast ? 0.16 : 0.11),
          )
        : (isNextQueue
            ? t.primary.withValues(
                alpha: t.isDark
                    ? (highContrast ? 0.22 : 0.16)
                    : (highContrast ? 0.16 : 0.10),
              )
            : (t.isDark
                ? Colors.white.withValues(alpha: highContrast ? 0.14 : 0.07)
                : Colors.black.withValues(alpha: highContrast ? 0.095 : 0.055)));

    final modePill = _QueueModePill(
      key: ValueKey('queue-inline-mode-${item.id}'),
      label: isSteer ? '插话' : '排队',
      icon: isSteer ? CupertinoIcons.bolt_fill : CupertinoIcons.clock,
      foreground: badgeColor,
      background: badgeColor.withValues(alpha: t.isDark ? 0.16 : 0.10),
      compact: true,
      busy: busy,
      tooltip: isSteer ? '已设为本轮插话' : '轻点切换为插话',
      onTap: enabled
          ? () => unawaited(
                _handleModeBadgeTap(
                  scope,
                  item,
                  online: online,
                  running: running,
                  ctrl: ctrl,
                ),
              )
          : null,
    );

    final actionCluster = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        modePill,
        if (canPinNext) ...[
          const SizedBox(width: 4),
          _QueueCompactAction(
            key: ValueKey('queue-inline-pin-${item.id}'),
            label: '将第 ${index + 1} 条置顶为下一条',
            tooltip: '置顶为下一条',
            onTap: busy
                ? null
                : () => unawaited(
                      _handlePinToNext(
                        scope,
                        item,
                        expectedQueueOrder: rawQueueOrder,
                        ctrl: ctrl,
                      ),
                    ),
            child: Padding(
              padding: const EdgeInsets.all(5),
              child: Icon(
                CupertinoIcons.arrow_up,
                color: t.primary,
                size: 14.5,
              ),
            ),
          ),
        ],
        if (canRecall) ...[
          const SizedBox(width: 2),
          _QueueCompactAction(
            key: ValueKey('queue-inline-recall-${item.id}'),
            label: '将第 ${index + 1} 条撤回到输入框',
            tooltip: '撤回至草稿',
            onTap: busy
                ? null
                : () => unawaited(_handleRecallItem(scope, item, ctrl)),
            child: Padding(
              padding: const EdgeInsets.all(5),
              child: Icon(
                CupertinoIcons.arrow_uturn_left,
                color: t.text2,
                size: 14,
              ),
            ),
          ),
        ],
      ],
    );

    return AnimatedContainer(
      key: ValueKey('queue-inline-row-${item.id}'),
      duration: _reduceMotion
          ? Duration.zero
          : const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      margin: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      padding: EdgeInsetsDirectional.fromSTEB(
        isSteer ? 6 : 8,
        7,
        8,
        7,
      ),
      decoration: BoxDecoration(
        color: rowWash,
        borderRadius: BorderRadius.circular(13),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (isSteer) ...[
                Container(
                  width: 2.5,
                  height: 20,
                  decoration: BoxDecoration(
                    color: t.warn,
                    borderRadius: BorderRadius.circular(99),
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Container(
                key: ValueKey('queue-inline-index-${item.id}'),
                width: 20,
                height: 20,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: numBg,
                  borderRadius: BorderRadius.circular(7),
                  border: highContrast
                      ? Border.all(
                          color: isSteer
                              ? t.warn
                              : (isNextQueue ? t.primary : t.sepStrong),
                          width: 0.85,
                        )
                      : null,
                ),
                child: Text(
                  '${index + 1}',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: numFg,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              const SizedBox(width: 9),
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _open(scope),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.cleanDisplayText,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight:
                              isSteer ? FontWeight.w500 : FontWeight.w400,
                          color: t.text,
                          height: 1.32,
                        ),
                      ),
                      if (metaParts.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 2),
                          child: Text(
                            metaParts.join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: t.text3,
                              height: 1.2,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              if (!isVeryNarrow) ...[
                const SizedBox(width: 8),
                actionCluster,
              ],
            ],
          ),
          if (isVeryNarrow)
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 29, top: 6),
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: actionCluster,
              ),
            ),
        ],
      ),
    );
  }

  List<QueuedMessageItem> _previewOrder(List<QueuedMessageItem> items) => [
        ...items.where((item) => item.mode == 'steer'),
        ...items.where((item) => item.mode != 'steer'),
      ];

  int _index(List<QueuedMessageItem> items, ChatQueueScope scope) {
    if (items.isEmpty) return 0;
    final selection = _previewSelection;
    if (selection == null || selection.$1 != scope) return 0;
    final i = items.indexWhere((item) => item.id == selection.$2);
    if (i >= 0) return i;
    return _lastPreviewSlot.clamp(0, items.length - 1);
  }

  void _browse(ChatQueueScope scope, int delta) {
    final live = ref.read(appProvider);
    if (live.queueScope != scope) return;
    final current = _previewOrder(live.queuedMessages);
    if (current.length < 2) return;
    final i = (_index(current, scope) + delta) % current.length;
    // Presentation state only; never mutates the queue or sends an RPC.
    setState(() {
      _discardPreviewMove();
      _dragScope = null;
      _lastBrowseDirection = delta >= 0 ? 1 : -1;
      _lastPreviewScope = scope;
      _lastPreviewSlot = i;
      _previewSelection = (scope, current[i].id);
    });
    unawaited(HapticFeedback.selectionClick());
  }

  List<String> _previewKeys(List<QueuedMessageItem> items) =>
      _previewOrder(items).map((item) => item.id).toList(growable: false);

  bool _matchesPreviewOrder(ChatQueueScope scope, List<String> order) {
    final live = ref.read(appProvider);
    return live.queueScope == scope &&
        listEquals(order, _previewKeys(live.queuedMessages));
  }

  void _discardPreviewMove() {
    _deckController?.stop();
    _previewMove = null;
  }

  void _beginPreviewDrag(ChatQueueScope scope, List<QueuedMessageItem> ordered) {
    if (_previewMove != null) setState(_discardPreviewMove);
    _dragScope = scope;
    _dragOrder = ordered.map((item) => item.id).toList(growable: false);
    _dragDistance = 0;
  }

  void _updatePreviewDrag(DragUpdateDetails event) {
    final scope = _dragScope;
    if (scope == null || !_matchesPreviewOrder(scope, _dragOrder)) return;
    _dragDistance += event.primaryDelta ?? 0;
    if (_reduceMotion) return;
    final current = _previewOrder(ref.read(appProvider).queuedMessages);
    if (current.length < 2) return;
    final fromIndex = _index(current, scope);
    final direction = _dragDistance <= 0 ? 1 : -1;
    final move = _previewMove;
    if (move == null || move.direction != direction) {
      final toIndex = (fromIndex + direction) % current.length;
      setState(() {
        _previewMove = _QueuePreviewMove(
          scope: scope,
          order: _dragOrder,
          from: current[fromIndex].id,
          to: current[toIndex].id,
          direction: direction,
        );
      });
    }
    _deckProgress.value = (_dragDistance.abs() / 51).clamp(0.0, 0.94);
  }

  void _endPreviewDrag([DragEndDetails? event]) {
    final scope = _dragScope;
    _dragScope = null;
    if (scope == null) return;
    if (!_matchesPreviewOrder(scope, _dragOrder)) {
      if (_previewMove != null) setState(_discardPreviewMove);
      return;
    }
    final distance = _dragDistance;
    final velocity = event?.primaryVelocity ?? 0;
    final flick = distance.abs() >= 8 &&
        velocity.abs() >= 440 &&
        velocity.sign == distance.sign;
    final accepted = event != null && (distance.abs() >= 14 || flick);
    if (accepted) {
      final current = _previewOrder(ref.read(appProvider).queuedMessages);
      if (current.length > 1) {
        final step = distance < 0 ? 1 : -1;
        final i = (_index(current, scope) + step) % current.length;
        setState(() {
          _lastBrowseDirection = step;
          _lastPreviewScope = scope;
          _lastPreviewSlot = i;
          _previewSelection = (scope, current[i].id);
        });
        unawaited(HapticFeedback.selectionClick());
      }
    }
    if (_previewMove != null) unawaited(_settlePreviewMove(accepted));
  }

  Future<void> _settlePreviewMove(bool accepted) async {
    final move = _previewMove;
    if (move == null) return;
    if (!_reduceMotion) {
      final goal = accepted ? 1.0 : 0.0;
      final remaining = (_deckProgress.value - goal).abs();
      try {
        await _deckProgress
            .animateTo(
              goal,
              duration: Duration(milliseconds: (100 + 72 * remaining).round()),
              curve: Curves.easeOutCubic,
            )
            .orCancel;
      } on TickerCanceled {
        return;
      }
    }
    if (mounted && identical(move, _previewMove)) {
      setState(_discardPreviewMove);
    }
  }
}

/// Crystalline modern Apple iOS 27 floating glass container with full
/// three-tier accessibility material support:
/// - `liquid` / `frosted`: [GrassBagFresnelGlassSurface] with distinct optical
///   blur sigma, tint opacity, and neutral hairline shadow (light mode only).
/// - `reduceTransparency` / `solid`: zero blur, zero shadow, clean `t.cardSolid`
///   backing with a neutral hairline border.
/// - `highContrast`: zero blur, zero shadow, crisp `t.sepStrong` (1.0px) outline.
class _FloatingLiquidGlassFrame extends StatelessWidget {
  const _FloatingLiquidGlassFrame({
    required this.tier,
    required this.child,
    this.isPill = false,
    this.borderRadius = 20.0,
  });

  final GrassBagGlassTier tier;
  final Widget child;
  final bool isPill;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final effectiveTier = resolveEffectiveGlassTier(context, tier);
    final isSolid = effectiveTier == GrassBagGlassTier.solid;
    final isLiquid = effectiveTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final reduceTransparency = isSolid ||
        highContrast ||
        GlassAccessibilityData.of(context).reduceTransparency;
    final radius = isPill ? 999.0 : borderRadius;

    if (reduceTransparency) {
      final side = highContrast
          ? BorderSide(color: t.sepStrong, width: 1.0)
          : BorderSide(color: t.sep, width: 0.65);
      final shape = isPill
          ? StadiumBorder(side: side)
          : RoundedSuperellipseBorder(
              borderRadius: BorderRadius.circular(radius),
              side: side,
            );
      final clippedChild = isPill
          ? ClipRRect(
              borderRadius: BorderRadius.circular(radius),
              clipBehavior: Clip.antiAlias,
              child: child,
            )
          : ClipRSuperellipse(
              borderRadius: BorderRadius.circular(radius),
              clipBehavior: Clip.antiAlias,
              child: child,
            );
      return DecoratedBox(
        key: const ValueKey('composer-queue-glass-frame'),
        decoration: ShapeDecoration(
          color: t.cardSolid,
          shape: shape,
          shadows: const [],
        ),
        child: clippedChild,
      );
    }

    final double blurSigma = isLiquid ? 14.0 : 22.0;
    final Color surfaceTint = t.isDark
        ? Color.lerp(t.cardSolid, Colors.white, isLiquid ? 0.045 : 0.06)!
            .withValues(alpha: isLiquid ? 0.54 : 0.72)
        : Colors.white.withValues(alpha: isLiquid ? 0.68 : 0.84);

    final shadows = t.isDark
        ? const <BoxShadow>[]
        : <BoxShadow>[
            BoxShadow(
              color: Colors.black.withValues(alpha: isLiquid ? 0.045 : 0.055),
              blurRadius: isPill ? 10 : 12,
              spreadRadius: -4,
              offset: Offset(0, isPill ? 2 : 2.5),
            ),
          ];

    final Widget surface = GrassBagGlassTierScope(
      tier: effectiveTier,
      child: GrassBagFresnelGlassSurface(
        borderRadius: borderRadius,
        isPill: isPill,
        tintColor: surfaceTint,
        paintTopSheen: false,
        clipBehavior: Clip.antiAlias,
        child: child,
      ),
    );

    final Widget filtered = isPill
        ? ClipRRect(
            borderRadius: BorderRadius.circular(radius),
            child: BackdropFilter(
              filter: ui.ImageFilter.blur(
                sigmaX: blurSigma,
                sigmaY: blurSigma,
                tileMode: ui.TileMode.clamp,
              ),
              child: surface,
            ),
          )
        : ClipRSuperellipse(
            borderRadius: BorderRadius.circular(radius),
            child: BackdropFilter(
              filter: ui.ImageFilter.blur(
                sigmaX: blurSigma,
                sigmaY: blurSigma,
                tileMode: ui.TileMode.clamp,
              ),
              child: surface,
            ),
          );

    return DecoratedBox(
      key: const ValueKey('composer-queue-glass-frame'),
      decoration: ShapeDecoration(
        shape: isPill
            ? const StadiumBorder()
            : RoundedSuperellipseBorder(
                borderRadius: BorderRadius.circular(radius),
              ),
        shadows: shadows,
      ),
      child: filtered,
    );
  }
}

/// Borderless inline status indicator (`6px dot` or crisp bolt + short text)
/// for the slim floating micro-strip — zero nested capsule or outline.
class _InlineModeTrigger extends StatelessWidget {
  const _InlineModeTrigger({
    super.key,
    required this.label,
    required this.color,
    required this.onTap,
    this.showBolt = false,
    this.showCheck = false,
    this.busy = false,
    this.tooltip,
  });

  final String label;
  final Color color;
  final VoidCallback? onTap;
  final bool showBolt;
  final bool showCheck;
  final bool busy;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final content = Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (busy)
            GrassBagActivityIndicator(radius: 5.5, color: color)
          else if (showBolt)
            Icon(CupertinoIcons.bolt_fill, size: 11.5, color: color)
          else if (showCheck)
            Icon(CupertinoIcons.checkmark, size: 11.5, color: color)
          else
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(shape: BoxShape.circle, color: color),
            ),
          SizedBox(width: busy || showBolt || showCheck ? 4 : 6),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: color,
              fontSize: 12,
              fontWeight: FontWeight.w600,
              height: 1.2,
              letterSpacing: 0.05,
            ),
          ),
        ],
      ),
    );
    if (onTap == null) return content;
    final interactive = Semantics(
      container: true,
      button: true,
      label: tooltip ?? label,
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: content,
      ),
    );
    return tooltip == null
        ? interactive
        : Tooltip(
            message: tooltip!,
            excludeFromSemantics: true,
            child: interactive,
          );
  }
}

/// Accessible borderless tap target for the slim floating micro-strip that
/// keeps clean 36pt+ touch ergonomics without inflating the bar to 48pt+.
class _SlimTapRegion extends StatelessWidget {
  const _SlimTapRegion({
    super.key,
    required this.label,
    required this.onTap,
    required this.child,
    this.tooltip,
    this.customActions,
  });

  final String label;
  final String? tooltip;
  final Map<CustomSemanticsAction, VoidCallback>? customActions;
  final VoidCallback? onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final interactive = Semantics(
      container: true,
      button: true,
      enabled: onTap != null,
      label: label,
      onTap: onTap,
      customSemanticsActions: customActions,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: child,
      ),
    );
    final tip = tooltip;
    return tip == null
        ? interactive
        : Tooltip(
            message: tip,
            excludeFromSemantics: true,
            child: interactive,
          );
  }
}

/// Whisper-slim vertical tick rail (18pt tall) tailored for the 37pt iOS 27
/// floating micro-strip so users immediately see vertical browse position
/// (`1/3`, `2/3`, `3/3`) without adding bulk or nested frames.
class _SlimTickRail extends StatelessWidget {
  const _SlimTickRail({
    required this.count,
    required this.index,
    required this.color,
    required this.muted,
  });

  final int count;
  final int index;
  final Color color;
  final Color muted;

  @override
  Widget build(BuildContext context) {
    final segments = count.clamp(2, 4);
    final safeIdx = index.clamp(0, count - 1);
    final highlighted = safeIdx * (segments - 1) ~/ (count - 1);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        SizedBox(
          height: 17,
          child: Column(
            children: [
              for (var i = 0; i < segments; i++)
                Expanded(
                  child: Container(
                    width: 2.2,
                    margin: EdgeInsets.only(top: i == 0 ? 0 : 1.8),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(2),
                      color: i == highlighted ? color : muted,
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(width: 3.5),
        Icon(
          CupertinoIcons.chevron_up_chevron_down,
          size: 10,
          color: GrassBagTokens.of(context).text3,
        ),
      ],
    );
  }
}

class _QueueModePill extends StatelessWidget {
  const _QueueModePill({
    super.key,
    required this.label,
    required this.icon,
    required this.foreground,
    required this.background,
    required this.onTap,
    this.compact = false,
    this.busy = false,
    this.tooltip,
  });

  final String label;
  final IconData icon;
  final Color foreground;
  final Color background;
  final VoidCallback? onTap;
  final bool compact;
  final bool busy;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final pill = AnimatedContainer(
      duration: GrassBagMotion.duration(
        context,
        const Duration(milliseconds: 160),
        reduced: Duration.zero,
      ),
      padding: EdgeInsets.symmetric(
        horizontal: compact ? 8 : 9,
        vertical: compact ? 3.5 : 4.5,
      ),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (busy)
            GrassBagActivityIndicator(radius: 5.5, color: foreground)
          else
            Icon(icon, size: 11, color: foreground),
          const SizedBox(width: 4.5),
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: foreground,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
                height: 1.2,
                letterSpacing: 0.05,
              ),
            ),
          ),
        ],
      ),
    );

    if (onTap == null) return pill;
    final interactive = Semantics(
      button: true,
      label: tooltip ?? label,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: pill,
      ),
    );
    return tooltip == null
        ? interactive
        : Tooltip(
            message: tooltip!,
            excludeFromSemantics: true,
            child: interactive,
          );
  }
}

class _InlineNoticeStrip extends StatelessWidget {
  const _InlineNoticeStrip({
    required this.message,
    required this.onDismiss,
  });

  final String message;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsetsDirectional.fromSTEB(12, 5, 8, 5),
        decoration: BoxDecoration(
          color: t.warn.withValues(alpha: t.isDark ? 0.14 : 0.09),
          border: Border(
            top: BorderSide(
              color: t.warn.withValues(alpha: 0.24),
              width: 0.5,
            ),
          ),
        ),
        child: Row(
          children: [
            Icon(
              CupertinoIcons.info_circle_fill,
              size: 13,
              color: t.warn,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                message,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w500,
                  color: t.warn,
                  height: 1.3,
                ),
              ),
            ),
            GestureDetector(
              onTap: onDismiss,
              behavior: HitTestBehavior.opaque,
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(
                  CupertinoIcons.xmark,
                  size: 11.5,
                  color: t.warn,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _QueueCompactAction extends StatelessWidget {
  const _QueueCompactAction({
    super.key,
    required this.label,
    required this.onTap,
    required this.child,
    this.tooltip,
  });

  final String label;
  final String? tooltip;
  final VoidCallback? onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final button = Semantics(
      container: true,
      button: true,
      enabled: onTap != null,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        child: Padding(
          padding: const EdgeInsets.all(2),
          child: child,
        ),
      ),
    );
    final tip = tooltip;
    return tip == null
        ? button
        : Tooltip(message: tip, excludeFromSemantics: true, child: button);
  }
}

class _QueuePreviewMove {
  const _QueuePreviewMove({
    required this.scope,
    required this.order,
    required this.from,
    required this.to,
    required this.direction,
  });

  final ChatQueueScope scope;
  final List<String> order;
  final String from;
  final String to;
  final int direction;
}

/// Minimalist vertical tick rail for Android in-place preview browsing.
class _QueueTickRail extends StatelessWidget {
  const _QueueTickRail({
    required this.count,
    required this.index,
    required this.color,
    required this.muted,
  });
  final int count, index;
  final Color color, muted;

  @override
  Widget build(BuildContext context) {
    final segments = count.clamp(2, 4);
    final highlighted = index * (segments - 1) ~/ (count - 1);
    return Row(mainAxisSize: MainAxisSize.min, children: [
      SizedBox(
        height: 28,
        child: Column(children: [
          for (var i = 0; i < segments; i++)
            Expanded(
              child: Container(
                width: 2.5,
                margin: EdgeInsets.only(top: i == 0 ? 0 : 2),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(2),
                  color: i == highlighted ? color : muted,
                ),
              ),
            ),
        ]),
      ),
      const SizedBox(width: 5),
      Icon(
        CupertinoIcons.chevron_up_chevron_down,
        size: 11,
        color: GrassBagTokens.of(context).text3,
      ),
    ]);
  }
}

/// Keyboard-focusable accessible button with 48x48 minimum touch target.
class _QueueButton extends StatelessWidget {
  const _QueueButton({
    super.key,
    required this.label,
    required this.onTap,
    required this.child,
    this.tooltip,
    this.customActions,
  });
  final String label;
  final String? tooltip;
  final Map<CustomSemanticsAction, VoidCallback>? customActions;
  final VoidCallback? onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final button = Semantics(
      container: true,
      label: label,
      button: true,
      enabled: onTap != null,
      onTap: onTap,
      customSemanticsActions: customActions,
      excludeSemantics: true,
      child: TextButton(
        onPressed: onTap,
        style: TextButton.styleFrom(
          minimumSize: const Size(48, 48),
          padding: EdgeInsets.zero,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(15)),
          foregroundColor: GrassBagTokens.of(context).primary,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.standard,
        ),
        child: child,
      ),
    );
    final tip = tooltip;
    return tip == null
        ? button
        : Tooltip(message: tip, excludeFromSemantics: true, child: button);
  }
}

class _QueueSheet extends ConsumerStatefulWidget {
  const _QueueSheet({
    required this.scope,
    required this.beforeRecall,
    this.kernelCapabilities,
  });
  final ChatQueueScope scope;
  final VoidCallback beforeRecall;
  final KernelCapabilities? kernelCapabilities;

  @override
  ConsumerState<_QueueSheet> createState() => _QueueSheetState();
}

class _QueueSheetState extends ConsumerState<_QueueSheet> {
  String? _expanded;
  String? _unconfirmed;
  bool _busy = false;
  GrassBagController get _ctrl => ref.read(appProvider.notifier);
  bool get _current => mounted && ref.read(appProvider).queueScope == widget.scope;
  bool _same(QueuedMessageItem q) {
    final live = ref.read(appProvider);
    if (!_current || !_isRuntimeConnected(live)) return false;
    final now = live.queuedMessages.where((item) => item.id == q.id).firstOrNull;
    return now == q && !q.syncPending;
  }

  Future<void> _act(Future<void> Function() task) async {
    if (_busy || !_current) return;
    setState(() => _busy = true);
    try {
      await task();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _close() {
    if (mounted && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop();
    }
  }

  void _edit(QueuedMessageItem q) {
    if (_busy || !_same(q) || !q.canEditInPlace) return;
    showGrassBagSheet<void>(
      context,
      title: q.mode == 'steer' ? '编辑插话引导' : '编辑排队消息',
      subtitle: '只修改这条消息，不改变顺序',
      preferredHeight: 310,
      bodyBuilder: (_) => _EditQueuedMessageSheetBody(
        item: q,
        scope: widget.scope,
        onBeforeRecall: widget.beforeRecall,
      ),
    );
  }

  Future<void> _recall(QueuedMessageItem q) async {
    if (!_same(q) || q.hasRemoteOnlyAttachments) return;
    widget.beforeRecall();
    if (await _ctrl.recallQueuedMessage(q.id) && _current) _close();
  }

  Future<void> _remove(QueuedMessageItem q) async {
    if (!_same(q)) return;
    if (q.hasRemoteOnlyAttachments) {
      final yes = await showGrassBagConfirmDialog(
        context,
        title: '移除这条消息？',
        message: '原附件仅在主机上，移除后无法在这里恢复。',
        confirmLabel: '移除消息',
        isDestructive: true,
      );
      if (yes != true || !_same(q)) return;
    }
    await _ctrl.removeQueuedMessage(q.id, allowUndo: !q.hasRemoteOnlyAttachments);
    if (_current && mounted) setState(() => _expanded = null);
  }

  Future<void> _advance(QueuedMessageItem q, {List<String>? expected}) async {
    if (!_same(q)) return;
    final accepted = expected == null
        ? await _ctrl.promoteQueuedMessage(q.id)
        : await _ctrl.moveQueuedTurnFirst(q.id, expected: expected);
    if (!mounted || !_current) return;
    setState(() {
      _expanded = null;
      _unconfirmed = accepted ? null : q.id;
    });
  }

  Future<void> _interrupt(QueuedMessageItem q) async {
    final confirm = await showGrassBagConfirmDialog(
      context,
      title: '打断当前回复？',
      message: '停止这轮回复，立即发送这条排队消息。',
      confirmLabel: '打断并发送',
      isDestructive: true,
    );
    if (confirm != true || !_same(q)) return;
    final live = ref.read(appProvider);
    if (!live.isStreaming || live.queuedMessages.length != 1) return;
    if (await _ctrl.sendQueuedMessageNow(q.id) && _current) _close();
  }

  Future<void> _batch(List<QueuedMessageItem> items, {required bool recall}) async {
    final yes = await showGrassBagConfirmDialog(
      context,
      title: recall ? '全部撤回到输入框？' : '清空待发队列？',
      message: recall
          ? '把 ${items.length} 条消息按顺序追加到当前草稿，不会发送。'
          : '移除这 ${items.length} 条待发消息，不会停止当前回复。此操作无法撤销。',
      confirmLabel: recall ? '全部撤回' : '清空队列',
      isDestructive: !recall,
    );
    if (!_current || yes != true) return;
    final live = ref.read(appProvider).queuedMessages;
    if (live.length != items.length || !items.every(_same)) {
      _ctrl.showToast('队列已更新，请重新确认', tone: ToastTone.info);
      return;
    }
    if (recall) {
      widget.beforeRecall();
      if (await _ctrl.recallAllQueuedMessages() && _current) _close();
    } else {
      await _ctrl.clearQueuedMessages();
    }
  }

  @override
  Widget build(BuildContext context) {
    final onTop = ModalRoute.isCurrentOf(context) == true;
    final (scope, items, running, idle, online, removed, hasNext, kernel) =
        ref.watch(
      appProvider.select(
        (s) => (
          s.queueScope,
          s.queuedMessages,
          s.isStreaming && !s.isStopping,
          !s.isStreaming && !s.isStopping,
          _isRuntimeConnected(s),
          s.lastRemovedQueuedMessage,
          s.liveCapabilities?.hasFeature('chat', 'queue-next-v1') == true,
          s.kernel,
        ),
      ),
    );
    if (scope != widget.scope || (items.isEmpty && removed == null && !_busy)) {
      if (onTop) WidgetsBinding.instance.addPostFrameCallback((_) => _close());
      return const SizedBox.shrink();
    }
    final t = GrassBagTokens.of(context);
    final supportsTurnQueueSteer =
        (widget.kernelCapabilities ?? kernel.capabilities).turnQueueSteer;
    final runtimeLabel = kernel.descriptor.shortName.trim().isNotEmpty
        ? kernel.descriptor.shortName.trim()
        : '引擎';
    final icons = _useAndroidPinnedQueue;
    Widget action(String label, IconData icon, {Color? color}) => icons
        ? Icon(icon, color: color ?? t.text2, size: 18)
        : Text(label, style: color != null ? TextStyle(color: color) : null);
    final steers = items.where((q) => q.mode == 'steer').toList(growable: false);
    final queue = items.where((q) => q.mode != 'steer').toList(growable: false);
    final all = [...steers, ...queue];
    final hasRemote = all.any((q) => q.hasRemoteOnlyAttachments);
    final canMove = supportsTurnQueueSteer && _ctrl.canMoveQueuedTurn;
    final order = queue.map((q) => q.id).toList(growable: false);
    final stacked = MediaQuery.sizeOf(context).width < 360 ||
        MediaQuery.textScalerOf(context).scale(15) > 18;
    final groups = <Object>[
      if (!online) '连接恢复后可管理队列',
      if (online && idle && items.isNotEmpty && !items.any((q) => q.syncPending))
        '发送一条新消息后，$runtimeLabel 会先按原顺序处理已有队列，无需重发。',
      if (steers.isNotEmpty) ...[
        running ? '插话 · 当前步骤后' : '插话 · 等待回复',
        ...steers,
      ],
      if (queue.isNotEmpty) ...[
        running ? '排队 · 本轮回复后' : '排队 · 等待发送',
        ...queue,
      ],
    ];
    final indices = {for (var i = 0; i < all.length; i++) all[i].id: i + 1};
    return AbsorbPointer(
      absorbing: _busy,
      child: ListView.builder(
        key: const ValueKey('queue-details'),
        primary: false,
        padding: EdgeInsets.only(bottom: icons ? 0 : 6),
        shrinkWrap: true,
        itemCount: groups.length + 1,
        itemBuilder: (context, index) {
          if (index == groups.length) {
            if (removed != null) {
              return Row(children: [
                Expanded(
                  child: Text(
                    '已移出 1 条消息',
                    style: TextStyle(color: t.text2, fontSize: 14),
                  ),
                ),
                _QueueButton(
                  label: '将刚移出的消息恢复到输入框，不会发送',
                  key: const ValueKey('queue-restore-removed'),
                  onTap: _busy
                      ? null
                      : () {
                          if (!_current) return;
                          widget.beforeRecall();
                          _ctrl.restoreRemovedQueueDraft(removed.id);
                          _close();
                        },
                  tooltip: icons ? '恢复草稿 · 不发送' : null,
                  child: action('恢复草稿', CupertinoIcons.arrow_counterclockwise),
                ),
              ]);
            }
            if (items.length < 2 ||
                !online ||
                !supportsTurnQueueSteer ||
                items.any((q) => q.syncPending)) {
              return const SizedBox.shrink();
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (icons) Divider(height: 1, thickness: 0.65, color: t.sep),
                Padding(
                  padding: EdgeInsets.only(top: icons ? 2 : 10),
                  child: Wrap(
                    alignment: icons
                        ? WrapAlignment.end
                        : WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (!hasRemote)
                        _QueueButton(
                          key: const ValueKey('queue-recall-all-btn'),
                          label: '全部撤回到输入框',
                          onTap: () => _act(() => _batch(items, recall: true)),
                          tooltip: icons ? '全部撤回到输入框 · 不发送' : null,
                          child: action(
                            '全部撤回到输入框',
                            CupertinoIcons.arrow_uturn_left_circle,
                          ),
                        ),
                      _QueueButton(
                        key: const ValueKey('queue-clear-all-btn'),
                        label: '清空队列',
                        onTap: () => _act(() => _batch(items, recall: false)),
                        tooltip: icons ? '清空队列…' : null,
                        child: action(
                          '清空队列',
                          CupertinoIcons.trash_circle,
                          color: t.text2,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          }
          final entry = groups[index];
          if (entry is String) {
            final isSteerHeading = entry.startsWith('插话');
            return Semantics(
              header: true,
              child: Padding(
                padding: icons
                    ? EdgeInsetsDirectional.fromSTEB(
                        6,
                        index == 0 ? 10 : 15,
                        6,
                        5,
                      )
                    : EdgeInsets.only(top: index == 0 ? 0 : 17, bottom: 4),
                child: Text(
                  entry,
                  style: TextStyle(
                    fontSize: icons ? 12.5 : 13.5,
                    fontWeight: FontWeight.w600,
                    color: isSteerHeading
                        ? t.warn
                        : (icons ? t.text2 : t.primary),
                  ),
                ),
              ),
            );
          }
          final q = entry as QueuedMessageItem;
          final n = indices[q.id]!;
          final expanded = _expanded == q.id;
          final enabled = online && !q.syncPending;
          final text = q.cleanDisplayText;
          void toggle() => setState(() => _expanded = expanded ? null : q.id);
          final count =
              q.attachments.isNotEmpty ? q.attachments.length : q.attachmentCount;
          final details = <String>[
            if (q.syncPending) '正在同步',
            if (q.hasQuote) q.quoteSourceLabel ?? '引用回复',
            for (final att in q.attachments.take(2)) att.name,
            if (count > q.attachments.take(2).length) '$count 个附件',
            if (q.references.isNotEmpty) '${q.references.length} 个引用',
          ];
          final canEdit = enabled && supportsTurnQueueSteer && q.canEditInPlace;
          final canRecall =
              enabled && supportsTurnQueueSteer && !q.hasRemoteOnlyAttachments;
          final canSteer =
              enabled && supportsTurnQueueSteer && running && q.mode == 'queue';
          final canPrioritize = canSteer && canMove && order.first != q.id;
          final recall = _QueueButton(
            key: ValueKey('queue-recall-${q.id}'),
            label: '撤回第 $n 条到输入框',
            onTap: () => _act(() => _recall(q)),
            tooltip: icons ? '撤回到输入框 · 不发送' : null,
            child: action('撤回', CupertinoIcons.arrow_uturn_left),
          );
          final nextAction = _QueueButton(
            key: ValueKey('queue-next-${q.id}'),
            label: '第 $n 条下轮优先，不打断当前回复',
            onTap: () => _act(() => _advance(q, expected: order)),
            tooltip: icons ? '下轮优先 · 不打断' : null,
            child: action(
              stacked ? '下轮优先' : '优先',
              CupertinoIcons.arrow_up,
            ),
          );
          final actions = [
            if (canPrioritize && !icons) nextAction,
            if (canSteer)
              _QueueButton(
                key: ValueKey('queue-promote-${q.id}'),
                label: '将第 $n 条改为插话，当前步骤后加入本轮',
                onTap: () => _act(() => _advance(q)),
                tooltip: icons ? '插话 · 加入本轮' : null,
                child: action(
                  '插话',
                  CupertinoIcons.bubble_left_bubble_right,
                ),
              ),
            if (canPrioritize && icons) nextAction,
            if (canRecall && (icons || !canSteer)) recall,
          ];
          return Column(
            key: ValueKey('queue-tile-${q.id}'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(children: [
                Expanded(
                  child: _QueueButton(
                    key: ValueKey('queue-text-${q.id}'),
                    label: [
                      '第 $n 条',
                      text,
                      ...details,
                      canEdit ? '编辑文字' : '查看详情',
                    ].join('，'),
                    onTap: canEdit ? () => _edit(q) : toggle,
                    child: Padding(
                      padding: icons
                          ? const EdgeInsetsDirectional.fromSTEB(6, 9, 2, 9)
                          : const EdgeInsets.symmetric(vertical: 12),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (!icons)
                            SizedBox(
                              width: 24,
                              child: Text(
                                '$n',
                                style: TextStyle(
                                  color: q.mode == 'steer' ? t.warn : t.text3,
                                  fontSize: 14,
                                  height: 1.5,
                                  fontWeight: FontWeight.w600,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (icons)
                                  Text.rich(
                                    TextSpan(children: [
                                      TextSpan(
                                        text: '$n  ',
                                        style: TextStyle(
                                          color: q.mode == 'steer'
                                              ? t.warn
                                              : t.text3,
                                          fontSize: 13.5,
                                          fontWeight: FontWeight.w600,
                                          fontFeatures: const [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                      ),
                                      TextSpan(text: text),
                                    ]),
                                    textAlign: TextAlign.start,
                                    maxLines: expanded ? null : 2,
                                    overflow: expanded
                                        ? null
                                        : TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      height: 1.40,
                                      fontWeight: FontWeight.w400,
                                      color: t.text,
                                    ),
                                  )
                                else
                                  Text(
                                    text,
                                    maxLines: expanded ? null : 2,
                                    overflow: expanded
                                        ? null
                                        : TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      height: 1.45,
                                      fontWeight: FontWeight.w400,
                                      color: t.text,
                                    ),
                                  ),
                                if (details.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 4),
                                    child: Wrap(
                                      spacing: 8,
                                      runSpacing: 3,
                                      children: [
                                        for (final note in details)
                                          Text(
                                            note,
                                            style: TextStyle(
                                              fontSize: 12.5,
                                              color: t.text2,
                                            ),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                if (!stacked) ...actions,
                _QueueButton(
                  key: ValueKey('queue-more-${q.id}'),
                  label: expanded ? '收起第 $n 条操作' : '第 $n 条更多操作',
                  onTap: toggle,
                  tooltip: icons ? (expanded ? '收起操作' : '更多操作') : null,
                  child: Icon(
                    expanded
                        ? CupertinoIcons.chevron_up
                        : CupertinoIcons.ellipsis,
                    size: icons ? 18 : 20,
                    color: icons ? t.text3 : t.text2,
                  ),
                ),
              ]),
              if (stacked)
                Wrap(
                  alignment: icons ? WrapAlignment.end : WrapAlignment.start,
                  spacing: icons ? 0 : 12,
                  children: actions,
                ),
              if (_unconfirmed == q.id)
                Semantics(
                  liveRegion: true,
                  child: Text(
                    '未确认更改，请核对最新顺序。',
                    style: TextStyle(color: t.warn, fontSize: 13),
                  ),
                ),
              if (expanded) ...[
                if (q.hasRemoteOnlyAttachments)
                  Text(
                    '附件只在主机上，不能撤回到输入框。',
                    style: TextStyle(color: t.text2, fontSize: 13),
                  ),
                if (enabled && supportsTurnQueueSteer)
                  Wrap(spacing: 14, children: [
                    if (canEdit)
                      _QueueButton(
                        key: ValueKey('queue-edit-${q.id}'),
                        label: '编辑第 $n 条文字',
                        onTap: () => _edit(q),
                        tooltip: icons ? '编辑这条消息' : null,
                        child: action('编辑文字', CupertinoIcons.pencil),
                      ),
                    if (!icons && canSteer && canRecall) recall,
                    if (running && items.length == 1 && canRecall)
                      _QueueButton(
                        key: ValueKey('queue-interrupt-${q.id}'),
                        label: '打断当前回复并发送第 $n 条',
                        onTap: () => _act(() => _interrupt(q)),
                        tooltip: icons ? '打断并发送…' : null,
                        child: action('打断并发送', CupertinoIcons.bolt),
                      ),
                    _QueueButton(
                      key: ValueKey('queue-remove-${q.id}'),
                      label: '移除第 $n 条',
                      onTap: () => _act(() => _remove(q)),
                      tooltip: icons ? '移出队列' : null,
                      child: action('移除', CupertinoIcons.trash, color: t.err),
                    ),
                  ]),
                if (canSteer && queue.length > 1 && !canMove)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Text(
                      hasNext
                          ? '此队列暂不能调整顺序，插话会加入本轮。'
                          : '当前连接不支持优先。请更新并连接 GrassBag 桥接插件。',
                      style: TextStyle(color: t.text2, fontSize: 13),
                    ),
                  ),
              ],
              if (index + 1 < groups.length &&
                  groups[index + 1] is QueuedMessageItem)
                Divider(
                  height: 1,
                  thickness: icons ? 0.65 : null,
                  indent: icons ? 6 : 24,
                  endIndent: icons ? 6 : 0,
                  color: t.sep,
                ),
            ],
          );
        },
      ),
    );
  }
}

class _EditQueuedMessageSheetBody extends ConsumerStatefulWidget {
  const _EditQueuedMessageSheetBody({
    required this.item,
    required this.scope,
    required this.onBeforeRecall,
  });

  final QueuedMessageItem item;
  final ChatQueueScope scope;
  final VoidCallback onBeforeRecall;

  @override
  ConsumerState<_EditQueuedMessageSheetBody> createState() =>
      _EditQueuedMessageSheetBodyState();
}

class _EditQueuedMessageSheetBodyState
    extends ConsumerState<_EditQueuedMessageSheetBody> {
  late final _editCtrl = TextEditingController(text: widget.item.recallDraftText);
  bool _saving = false;

  Future<void> _save() async {
    if (_saving ||
        _editCtrl.value.composing.isValid &&
            !_editCtrl.value.composing.isCollapsed) {
      return;
    }
    final live = ref.read(appProvider);
    if (widget.scope != live.queueScope) return;
    final next = _editCtrl.text.trim();
    final ctrl = ref.read(appProvider.notifier);
    if (next.isEmpty) {
      ctrl.showToast('内容不能为空', tone: ToastTone.warn);
      return;
    }
    final current =
        live.queuedMessages.where((q) => q.id == widget.item.id).firstOrNull;
    if (current == null) {
      widget.onBeforeRecall();
      final existing = ctrl
          .getComposerDraftForScope(live.activeHostId, live.activeSessionId)
          .trim();
      ctrl.setComposerDraftForScope(
        live.activeHostId,
        live.activeSessionId,
        existing.isEmpty ? next : '$existing\n$next',
      );
      ctrl.bumpDraftHydratedSignal();
      Navigator.of(context).pop();
      ctrl.showToast('修改内容已放入输入框，未发送', tone: ToastTone.info);
      return;
    }
    if (!_isRuntimeConnected(live) ||
        !current.canEditInPlace ||
        current.text != widget.item.text) {
      ctrl.showToast('队列已变更或连接中断，请重新查看', tone: ToastTone.info);
      return;
    }
    setState(() => _saving = true);
    final ok = await ctrl.editQueuedMessage(
      current.id,
      next,
      rawSerializedText: next,
    );
    if (!mounted) return;
    if (ok && ModalRoute.of(context)?.isCurrent == true) {
      Navigator.of(context).pop();
    } else {
      setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    _editCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final (scope, tier, pending) = ref.watch(
      appProvider.select(
        (s) => (
          s.queueScope,
          s.glassTier,
          s.queuedMessages.any((q) => q.id == widget.item.id),
        ),
      ),
    );
    if (scope != widget.scope) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ModalRoute.of(context)?.isCurrent == true) {
          Navigator.of(context).pop();
        }
      });
      return const SizedBox.shrink();
    }
    return Focus(
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent &&
            (event.logicalKey == LogicalKeyboardKey.enter ||
                event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
            (HardwareKeyboard.instance.isMetaPressed ||
                HardwareKeyboard.instance.isControlPressed)) {
          _save();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      },
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!pending) ...[
            const GrassBagStatusBanner(
              tone: GrassBagBannerTone.info,
              icon: CupertinoIcons.paperplane_fill,
              title: '消息已离开队列',
              message: '可以把修改放进输入框，确认内容后再决定是否发送。',
              padding: EdgeInsets.all(10),
              borderRadius: 14,
            ),
            const SizedBox(height: 10),
          ],
          GrassBagTextField(
            controller: _editCtrl,
            placeholder: '输入新的消息内容…',
            maxLines: 8,
            minLines: 3,
            insideGlass: true,
            autofocus: true,
          ),
          const SizedBox(height: 14),
          Row(children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '取消',
                height: 48,
                tier: tier,
                insideGlass: true,
                onTap: () => Navigator.of(context).pop(),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: _saving
                    ? '正在保存'
                    : pending
                        ? '保存修改'
                        : '放入输入框',
                height: 48,
                tier: tier,
                insideGlass: true,
                onTap: _save,
              ),
            ),
          ]),
        ],
      ),
    );
  }
}
