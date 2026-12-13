import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../common/grassbag_sheets.dart';

/// One constant footprint above the composer. Only the first item's text is
/// laid out here. Attachment thumbnails and the rest of the queue are built on
/// demand, never per token or IN FRONT of the reading viewport.
class ComposerQueueDeck extends ConsumerStatefulWidget {
  const ComposerQueueDeck({
    super.key,
    required this.queuedMessages,
    required this.lastRemovedItem,
    required this.isStreaming,
    required this.tier,
    required this.onBeforeRecall,
  });
  final List<QueuedMessageItem> queuedMessages;
  final QueuedMessageItem? lastRemovedItem;
  final bool isStreaming;
  final GrassBagGlassTier tier;
  final VoidCallback onBeforeRecall;

  @override
  ConsumerState<ComposerQueueDeck> createState() => _ComposerQueueDeckState();
}

class _ComposerQueueDeckState extends ConsumerState<ComposerQueueDeck> {
  bool _paused = false;
  bool _opening = false;
  Timer? _wait;

  @override
  void initState() {
    super.initState();
    _paused = !widget.isStreaming && widget.queuedMessages.isNotEmpty;
  }

  @override
  void didUpdateWidget(covariant ComposerQueueDeck oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isStreaming == oldWidget.isStreaming &&
        widget.queuedMessages.isEmpty == oldWidget.queuedMessages.isEmpty) {
      return;
    }
    _wait?.cancel();
    _paused = false;
    // DSH may briefly report idle while advancing to the next turn.
    if (!widget.isStreaming && widget.queuedMessages.isNotEmpty) {
      _wait = Timer(const Duration(milliseconds: 650), () {
        if (mounted) setState(() => _paused = true);
      });
    }
  }

  @override
  void dispose() {
    _wait?.cancel();
    super.dispose();
  }

  Future<void> _open(ChatQueueScope scope) async {
    if (_opening || ref.read(appProvider).queueScope != scope) return;
    _opening = true;
    final beforeRecall = widget.onBeforeRecall;
    try {
      await showGrassBagSheet<void>(
        context,
        title: '消息队列',
        preferredHeight: 560,
        scrollableBody: false,
        shrinkWrapBody: true,
        bodyBuilder: (_) => _QueueSheet(
          scope: scope,
          beforeRecall: beforeRecall,
        ),
      );
    } finally {
      _opening = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final items = widget.queuedMessages;
    final removed = widget.lastRemovedItem;
    if (items.isEmpty && removed == null) return const SizedBox.shrink();
    final (scope, online) = ref.watch(
      appProvider.select((s) => (s.queueScope, s.isDshConnected)),
    );
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final first = items.where((q) => q.mode == 'steer').firstOrNull ?? items.firstOrNull;
    final paused = _paused && first != null && online;
    final heading = first == null
        ? '已移出队列'
        : !online
            ? '等待重新连接'
            : first.syncPending
                ? '正在同步'
                : paused
                    ? '待发队列已暂停'
                    : first.mode == 'steer'
                        ? '即将插话'
                        : '本轮后发送';
    final steering = items.where((q) => q.mode == 'steer').length;
    final waiting = items.length - steering;
    final mixed = online && !paused && first?.syncPending == false && steering > 0 && waiting > 0;
    final caption = mixed
        ? '插话 $steering · 排队 $waiting'
        : items.length > 1
            ? '$heading · 共 ${items.length} 条'
            : heading;
    final text = (first ?? removed!).cleanDisplayText;
    final color = paused || !online ? t.warn : t.primary;
    final contents = Padding(
      padding: const EdgeInsetsDirectional.only(start: 14, end: 12, top: 7, bottom: 7),
      child: Row(
        children: [
          Icon(
              first == null
                  ? CupertinoIcons.checkmark
                  : paused || !online
                      ? CupertinoIcons.pause_circle
                      : CupertinoIcons.list_bullet,
              color: color,
              size: 19),
          const SizedBox(width: 11),
          Expanded(
              child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(caption,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: color, fontWeight: FontWeight.w600, fontSize: 12, height: 1.32)),
              const SizedBox(height: 2),
              Text(text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: t.text, fontSize: 14.5, height: 1.35)),
            ],
          )),
          if (first != null) ...[
            const SizedBox(width: 8),
            Icon(CupertinoIcons.chevron_up, size: 14, color: t.text2),
          ],
        ],
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
      child: GrassBagGlass(
        key: const ValueKey('composer-queue-deck'),
        tier: widget.tier,
        borderRadius: 21,
        elevated: true,
        useCardQuality: false,
        interactiveGlow: false,
        child: Row(
          children: [
            Expanded(
              child: first == null
                  ? contents
                  : _QueueButton(
                      key: const ValueKey('queue-collapse-toggle'),
                      label: '查看消息队列，$caption，下一条：$text',
                      onTap: () => _open(scope),
                      child: contents,
                    ),
            ),
            if (removed != null)
              _QueueButton(
                key: const ValueKey('queue-restore-draft'),
                label: '将刚移出的消息恢复到输入框，不会发送',
                onTap: () {
                  if (ref.read(appProvider).queueScope != scope) return;
                  widget.onBeforeRecall();
                  ctrl.restoreRemovedQueueDraft(removed.id);
                },
                child: _EndLabel('恢复草稿', t.primary),
              )
            else if (online && first != null && !first.syncPending && !first.hasRemoteOnlyAttachments) ...[
              if (paused)
                _QueueButton(
                  key: const ValueKey('queue-resume-send-btn'),
                  label: '发送下一条：$text',
                  onTap: () {
                    final live = ref.read(appProvider);
                    if (live.queueScope != scope || live.isStreaming || !live.isDshConnected) return;
                    unawaited(ctrl.sendQueuedMessageNow(first.id));
                  },
                  child: _EndLabel('发送', t.primary),
                )
              else if (items.length == 1)
                _QueueButton(
                  key: const ValueKey('queue-recall-next'),
                  label: '撤回到输入框',
                  onTap: () {
                    if (ref.read(appProvider).queueScope != scope) return;
                    widget.onBeforeRecall();
                    unawaited(ctrl.recallQueuedMessage(first.id));
                  },
                  child: _EndLabel('撤回', t.primary),
                ),
            ],
          ],
        ),
      ),
    );
  }
}

class _EndLabel extends StatelessWidget {
  const _EndLabel(this.text, this.color);
  final String text;
  final Color color;
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsetsDirectional.only(start: 12, end: 15),
        decoration: BoxDecoration(
            border: BorderDirectional(start: BorderSide(width: 0.6, color: GrassBagTokens.of(context).sep))),
        child: Text(text, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: color)),
      );
}

/// This is an actual keyboard-focusable button, not a tap detector with a
/// tooltip. The accessible label names the action AND the affected occurrence.
class _QueueButton extends StatelessWidget {
  const _QueueButton({super.key, required this.label, required this.onTap, required this.child});
  final String label;
  final VoidCallback? onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: label,
      button: true,
      enabled: onTap != null,
      onTap: onTap,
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
  }
}

class _QueueSheet extends ConsumerStatefulWidget {
  const _QueueSheet({required this.scope, required this.beforeRecall});
  final ChatQueueScope scope;
  final VoidCallback beforeRecall;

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
    if (!_current || !ref.read(appProvider).isDshConnected) return false;
    final now = ref.read(appProvider).queuedMessages.where((item) => item.id == q.id).firstOrNull;
    return now != null && now.text == q.text && now.mode == q.mode && !now.syncPending;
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
    if (mounted && ModalRoute.of(context)?.isCurrent == true) Navigator.of(context).pop();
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
      final yes = await showGrassBagConfirmDialog(context,
          title: '移除这条消息？', message: '原附件仅在主机上，移除后无法在这里恢复。', confirmLabel: '移除消息', isDestructive: true);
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
    final confirm = await showGrassBagConfirmDialog(context,
        title: '打断当前回复？', message: '停止这轮回复，立即发送这条排队消息。', confirmLabel: '打断并发送', isDestructive: true);
    if (confirm != true || !_same(q)) return;
    final live = ref.read(appProvider);
    if (!live.isStreaming || live.queuedMessages.length != 1) return;
    if (await _ctrl.sendQueuedMessageNow(q.id) && _current) _close();
  }

  Future<void> _batch(List<QueuedMessageItem> items, {required bool recall}) async {
    final yes = await showGrassBagConfirmDialog(
      context,
      title: recall ? '全部撤回到输入框？' : '清空待发队列？',
      message:
          recall ? '把 ${items.length} 条消息按顺序追加到当前草稿，不会发送。' : '移除这 ${items.length} 条待发消息，不会停止当前回复。此操作无法撤销。',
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
    final (scope, items, running, online, removed, hasNext) = ref.watch(appProvider.select(
      (s) => (
        s.queueScope,
        s.queuedMessages,
        s.isStreaming && !s.isStopping,
        s.isDshConnected,
        s.lastRemovedQueuedMessage,
        s.liveCapabilities?.hasFeature('chat', 'queue-next-v1') == true,
      ),
    ));
    if (scope != widget.scope || (items.isEmpty && removed == null && !_busy)) {
      if (onTop) WidgetsBinding.instance.addPostFrameCallback((_) => _close());
      return const SizedBox.shrink();
    }
    final t = GrassBagTokens.of(context);
    final steers = items.where((q) => q.mode == 'steer').toList(growable: false);
    final queue = items.where((q) => q.mode != 'steer').toList(growable: false);
    final all = [...steers, ...queue];
    final hasRemote = all.any((q) => q.hasRemoteOnlyAttachments);
    final canMove = _ctrl.canMoveQueuedTurn;
    final order = queue.map((q) => q.id).toList(growable: false);
    final stacked = MediaQuery.sizeOf(context).width < 360 ||
        MediaQuery.textScalerOf(context).scale(15) > 18;
    final groups = <Object>[
      if (!online) '连接恢复后可管理队列',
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
          padding: const EdgeInsets.only(bottom: 6),
          shrinkWrap: true,
          itemCount: groups.length + 1,
          itemBuilder: (context, index) {
            if (index == groups.length) {
              if (removed != null) {
                return Row(children: [
                  Expanded(child: Text('已移出 1 条消息', style: TextStyle(color: t.text2, fontSize: 14))),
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
                      child: const Text('恢复草稿')),
                ]);
              }
              if (items.length < 2 || !online || items.any((q) => q.syncPending)) {
                return const SizedBox.shrink();
              }
              return Padding(
                padding: const EdgeInsets.only(top: 10),
                child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (!hasRemote)
                        _QueueButton(
                            key: const ValueKey('queue-recall-all-btn'),
                            label: '全部撤回到输入框',
                            onTap: () => _act(() => _batch(items, recall: true)),
                            child: const Text('全部撤回到输入框')),
                      _QueueButton(
                          key: const ValueKey('queue-clear-all-btn'),
                          label: '清空队列',
                          onTap: () => _act(() => _batch(items, recall: false)),
                          child: Text('清空队列', style: TextStyle(color: t.text2))),
                    ]),
              );
            }
            final entry = groups[index];
            if (entry is String) {
              return Semantics(
                  header: true,
                  child: Padding(
                    padding: EdgeInsets.only(top: index == 0 ? 0 : 17, bottom: 4),
                    child: Text(entry,
                        style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.primary)),
                  ));
            }
            final q = entry as QueuedMessageItem;
            final n = indices[q.id]!;
            final expanded = _expanded == q.id;
            final enabled = online && !q.syncPending;
            final text = q.cleanDisplayText;
            void toggle() => setState(() => _expanded = expanded ? null : q.id);
            final count = q.attachments.isNotEmpty ? q.attachments.length : q.attachmentCount;
            final details = <String>[
              if (q.syncPending) '正在同步',
              if (q.hasQuote) q.quoteSourceLabel ?? '引用回复',
              for (final att in q.attachments.take(2)) att.name,
              if (count > q.attachments.take(2).length) '$count 个附件',
              if (q.references.isNotEmpty) '${q.references.length} 个引用',
            ];
            final canEdit = enabled && q.canEditInPlace;
            final canRecall = enabled && !q.hasRemoteOnlyAttachments;
            final canSteer = enabled && running && q.mode == 'queue';
            final canPrioritize = canSteer && canMove && order.first != q.id;
            final recall = _QueueButton(
                key: ValueKey('queue-recall-${q.id}'),
                label: '撤回第 $n 条到输入框',
                onTap: () => _act(() => _recall(q)),
                child: const Text('撤回'));
            final actions = [
              if (canPrioritize)
                _QueueButton(
                    key: ValueKey('queue-next-${q.id}'),
                    label: '第 $n 条下轮优先，不打断当前回复',
                    onTap: () => _act(() => _advance(q, expected: order)),
                    child: Text(stacked ? '下轮优先' : '优先')),
              if (canSteer)
                _QueueButton(
                    key: ValueKey('queue-promote-${q.id}'),
                    label: '将第 $n 条改为插话，当前步骤后加入本轮',
                    onTap: () => _act(() => _advance(q)),
                    child: const Text('插话'))
              else if (canRecall)
                recall,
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
                    label: ['第 $n 条', text, ...details, canEdit ? '编辑文字' : '查看详情'].join('，'),
                    onTap: canEdit ? () => _edit(q) : toggle,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        SizedBox(
                            width: 24,
                            child: Text('$n',
                                style: TextStyle(
                                    color: t.text3,
                                    fontSize: 14,
                                    height: 1.5,
                                    fontWeight: FontWeight.w500,
                                    fontFeatures: const [FontFeature.tabularFigures()]))),
                        Expanded(
                            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(text,
                              maxLines: expanded ? null : 2,
                              overflow: expanded ? null : TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 15, height: 1.45, fontWeight: FontWeight.w400, color: t.text)),
                          if (details.isNotEmpty)
                            Padding(
                                padding: const EdgeInsets.only(top: 4),
                                child: Wrap(spacing: 8, runSpacing: 3, children: [
                                  for (final note in details)
                                    Text(note,
                                        style: TextStyle(fontSize: 12.5, color: t.text2),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis),
                                ])),
                        ])),
                      ]),
                    ),
                  )),
                  if (!stacked) ...actions,
                  _QueueButton(
                      key: ValueKey('queue-more-${q.id}'),
                      label: expanded ? '收起第 $n 条操作' : '第 $n 条更多操作',
                      onTap: toggle,
                      child: Icon(expanded ? CupertinoIcons.chevron_up : CupertinoIcons.ellipsis,
                          size: 20, color: t.text2)),
                ]),
                if (stacked) Wrap(alignment: WrapAlignment.start, spacing: 12, children: actions),
                if (_unconfirmed == q.id)
                  Semantics(
                    liveRegion: true,
                    child: Text('未确认更改，请核对最新顺序。', style: TextStyle(color: t.warn, fontSize: 13)),
                  ),
                if (expanded) ...[
                  if (q.hasRemoteOnlyAttachments)
                    Text('附件只在主机上，不能撤回到输入框。', style: TextStyle(color: t.text2, fontSize: 13)),
                  if (enabled)
                    Wrap(spacing: 14, children: [
                      if (canEdit)
                        _QueueButton(
                            key: ValueKey('queue-edit-${q.id}'),
                            label: '编辑第 $n 条文字',
                            onTap: () => _edit(q),
                            child: const Text('编辑文字')),
                      if (canSteer && canRecall) recall,
                      if (running && items.length == 1 && canRecall)
                        _QueueButton(
                            key: ValueKey('queue-interrupt-${q.id}'),
                            label: '打断当前回复并发送第 $n 条',
                            onTap: () => _act(() => _interrupt(q)),
                            child: const Text('打断并发送')),
                      _QueueButton(
                          key: ValueKey('queue-remove-${q.id}'),
                          label: '移除第 $n 条',
                          onTap: () => _act(() => _remove(q)),
                          child: Text('移除', style: TextStyle(color: t.err))),
                    ]),
                  if (canSteer && queue.length > 1 && !canMove)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 10),
                      child: Text(
                        hasNext ? '此队列暂不能调整顺序，插话会加入本轮。' : '当前连接不支持优先。请更新并连接 GrassBag 桥接插件。',
                        style: TextStyle(color: t.text2, fontSize: 13),
                      ),
                    ),
                ],
                if (index + 1 < groups.length && groups[index + 1] is QueuedMessageItem)
                  Divider(height: 1, indent: 24, color: t.sep),
              ],
            );
          },
        ));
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
  ConsumerState<_EditQueuedMessageSheetBody> createState() => _EditQueuedMessageSheetBodyState();
}

class _EditQueuedMessageSheetBodyState extends ConsumerState<_EditQueuedMessageSheetBody> {
  late final _editCtrl = TextEditingController(text: widget.item.recallDraftText);
  bool _saving = false;

  Future<void> _save() async {
    if (_saving || _editCtrl.value.composing.isValid && !_editCtrl.value.composing.isCollapsed) return;
    final live = ref.read(appProvider);
    if (widget.scope != live.queueScope) return;
    final next = _editCtrl.text.trim();
    final ctrl = ref.read(appProvider.notifier);
    if (next.isEmpty) {
      ctrl.showToast('内容不能为空', tone: ToastTone.warn);
      return;
    }
    final current = live.queuedMessages.where((q) => q.id == widget.item.id).firstOrNull;
    if (current == null) {
      widget.onBeforeRecall();
      final existing = ctrl.getComposerDraftForScope(live.activeHostId, live.activeSessionId).trim();
      ctrl.setComposerDraftForScope(
          live.activeHostId, live.activeSessionId, existing.isEmpty ? next : '$existing\n$next');
      ctrl.bumpDraftHydratedSignal();
      Navigator.of(context).pop();
      ctrl.showToast('修改内容已放入输入框，未发送', tone: ToastTone.info);
      return;
    }
    if (!live.isDshConnected || !current.canEditInPlace || current.text != widget.item.text) {
      ctrl.showToast('队列已变更或连接中断，请重新查看', tone: ToastTone.info);
      return;
    }
    setState(() => _saving = true);
    final ok = await ctrl.editQueuedMessage(current.id, next, rawSerializedText: next);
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
    final (scope, tier, pending) = ref.watch(appProvider
        .select((s) => (s.queueScope, s.glassTier, s.queuedMessages.any((q) => q.id == widget.item.id))));
    if (scope != widget.scope) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ModalRoute.of(context)?.isCurrent == true) Navigator.of(context).pop();
      });
      return const SizedBox.shrink();
    }
    return Focus(
      onKeyEvent: (_, event) {
        if (event is KeyDownEvent &&
            (event.logicalKey == LogicalKeyboardKey.enter ||
                event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
            (HardwareKeyboard.instance.isMetaPressed || HardwareKeyboard.instance.isControlPressed)) {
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
                borderRadius: 14),
            const SizedBox(height: 10),
          ],
          GrassBagTextField(
              controller: _editCtrl,
              placeholder: '输入新的消息内容…',
              maxLines: 8,
              minLines: 3,
              insideGlass: true,
              autofocus: true),
          const SizedBox(height: 14),
          Row(children: [
            Expanded(
                child: GrassBagSecondaryGlassButton(
                    label: '取消',
                    height: 48,
                    tier: tier,
                    insideGlass: true,
                    onTap: () => Navigator.of(context).pop())),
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
                    onTap: _save)),
          ]),
        ],
      ),
    );
  }
}
