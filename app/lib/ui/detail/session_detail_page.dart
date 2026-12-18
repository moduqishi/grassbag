import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';

import '../../services/models_dev_service.dart';
import '../../services/native_bridge.dart';
import '../../services/session_markdown_exporter.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/file_preview_sheet.dart';
import '../common/grassbag_sheets.dart';
import '../common/live_port_preview_sheet.dart';
import '../common/preview_highlight_utils.dart';
import '../features/jobs_page.dart';
import '../features/subagents_page.dart';
import '../terminal/terminal_page.dart';

export '../common/file_preview_sheet.dart' show showWorkspaceFilePreviewSheet;

/// Session Detail (Phone Full-Screen Page) & Docked Right Workbench (Tablet Inspector)
/// implementing all 6 Workbench tabs from `docs/ia-and-flows.md`:
/// `文件 · 改动 · 终端 · 进度 · 轨迹 · 子代理`.
class SessionDetailContent extends ConsumerStatefulWidget {
  const SessionDetailContent({
    super.key,
    required this.isTabletPane,
    required this.onOpenTerminal,
    required this.onOpenWebUi,
    required this.onOpenHostDetail,
    this.onJumpToTurn,
    this.onClose,
    this.initialTab = 0,
    this.paneWidth = 368.0,
  });

  final bool isTabletPane;
  final VoidCallback onOpenTerminal;
  final VoidCallback onOpenWebUi;
  final ValueChanged<String> onOpenHostDetail;
  final ValueChanged<String>? onJumpToTurn;
  final VoidCallback? onClose;
  final int initialTab;
  final double paneWidth;

  @override
  ConsumerState<SessionDetailContent> createState() => _SessionDetailContentState();
}

class _SessionDetailContentState extends ConsumerState<SessionDetailContent> {
  late int _tab;
  final ScrollController _scrollCtrl = ScrollController();
  final Map<int, double> _tabScrollOffsets = {};
  final List<WorkspaceFileNode> _dirStack = [];
  final TextEditingController _todoCtrl = TextEditingController();
  final TextEditingController _fileFilterCtrl = TextEditingController();
  final Set<String> _collapsedDiffPaths = <String>{};
  final Set<String> _manuallyExpandedDiffPaths = <String>{};
  String _fileFilterQuery = '';
  bool _showAllTimelineSteps = false;
  bool _showAllTurnsUsage = false;
  bool _compacting = false;
  bool _forking = false;
  bool _loadingDiffs = false;
  String? _pendingDiffScope;
  bool _loadingTerminals = false;
  int _diffLoadSeq = 0;
  int _termLoadSeq = 0;
  int _fileLoadSeq = 0;
  List<Map<String, dynamic>> _liveTerminals = const [];
  bool _loadingFiles = false;
  String? _loadingDirPath;
  bool _exportingSession = false;
  final ScrollController _breadcrumbScrollCtrl = ScrollController();
  final TextEditingController _commitMsgCtrl = TextEditingController();
  Map<String, dynamic> _gitStatus = const {};
  bool _committingGit = false;
  bool _pushingGit = false;
  final Set<String> _busyGitPaths = <String>{};

  void _scrollBreadcrumbsToEnd({bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_breadcrumbScrollCtrl.hasClients) return;
      final max = _breadcrumbScrollCtrl.position.maxScrollExtent;
      if (animate && !GrassBagMotion.reduceMotion(context)) {
        unawaited(
          _breadcrumbScrollCtrl.animateTo(
            max,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
          ),
        );
      } else {
        _breadcrumbScrollCtrl.jumpTo(max);
      }
    });
  }

  static const _tabLabels = ['文件', '改动', '终端', '进度', '轨迹', '子代理'];

  SessionMarkdownExportResult _buildMarkdownExportResult(
    GrassBagAppState snap, {
    required bool includeThinking,
  }) {
    final isTemp = snap.isTemporaryChat;
    final session = snap.activeSession;
    final title = session?.title ?? (isTemp ? '临时聊天' : '新对话');
    final fileChanges = [
      for (final diff in snap.workspaceDiffs)
        SessionExportFileChange(
          path: diff.path,
          added: diff.added,
          removed: diff.removed,
          previousPath: diff.previousPath,
          summary: diff.summary,
          binary: diff.binary,
          untracked: diff.untracked,
        ),
    ];
    return SessionMarkdownExporter.export(
      title: title,
      turns: snap.turns,
      sessionId: isTemp ? null : snap.activeSessionId,
      workspaceName: isTemp ? null : snap.activeWorkspaceDisplayName,
      modelName: snap.modelName,
      fileChanges: fileChanges,
      options: SessionMarkdownExportOptions(
        includeThinking: includeThinking,
        isTemporaryChat: isTemp,
        hasUnloadedHistory: snap.hasMoreTurns,
      ),
    );
  }

  Future<void> _copySessionMarkdown({
    required bool includeThinking,
    BuildContext? closeSheetContext,
  }) async {
    final snap = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final result = _buildMarkdownExportResult(
      snap,
      includeThinking: includeThinking,
    );
    await Clipboard.setData(ClipboardData(text: result.markdown));
    if (closeSheetContext != null && closeSheetContext.mounted) {
      Navigator.of(closeSheetContext).pop();
    }
    ctrl.showToast(
      result.isTemporaryChat
          ? '已复制 Markdown（临时聊天不保存文件）'
          : '已复制 Markdown',
      tone: ToastTone.ok,
    );
  }

  void _showQuickExportAndShareSheet(BuildContext context) {
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final isTemp = state.isTemporaryChat;
    var includeThinking = false;
    showGrassBagSheet<void>(
      context,
      title: '导出 Markdown',
      subtitle: isTemp ? '仅内存复制到剪贴板，不保存文件' : '标准 GFM 格式，支持折叠思考过程',
      icon: CupertinoIcons.doc_text,
      bodyBuilder: (ctx) {
        final t = GrassBagTokens.of(ctx);
        return StatefulBuilder(
          builder: (sheetCtx, setSheetState) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (isTemp) ...[
                  GrassBagFresnelGlassSurface(
                    borderRadius: 14,
                    elevated: false,
                    paintTopSheen: true,
                    tintColor: t.isDark
                        ? t.primary.withValues(alpha: 0.14)
                        : Color.lerp(Colors.white, t.primary, 0.08)!.withValues(alpha: 0.72),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                    child: Row(
                      children: [
                        Icon(
                          CupertinoIcons.lock_shield_fill,
                          size: 16,
                          color: t.primary,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            '临时聊天守卫 · 仅内存复制，不写入文件与缓存',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: t.text,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                ],
                GrassBagSheetSection(
                  dividerIndent: 52,
                  children: [
                    GrassBagListTile(
                      leading: GrassBagSquircleIcon(
                        icon: CupertinoIcons.lightbulb_fill,
                        color: t.dusk,
                        size: 32,
                        iconSize: 15,
                      ),
                      title: Text(
                        '包含思考过程',
                        style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                      ),
                      subtitle: const Text('使用折叠块附带模型思考链'),
                      trailing: GrassBagGlassSwitch(
                        value: includeThinking,
                        tier: state.glassTier,
                        activeColor: t.primary,
                        onChanged: (v) => setSheetState(() => includeThinking = v),
                      ),
                      onTap: () => setSheetState(() => includeThinking = !includeThinking),
                    ),
                    GrassBagListTile(
                      leading: GrassBagSquircleIcon(
                        icon: CupertinoIcons.doc_on_doc_fill,
                        color: t.primary,
                        size: 32,
                        iconSize: 15,
                      ),
                      title: Text(
                        '复制 Markdown',
                        style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                      ),
                      subtitle: Text(
                        isTemp
                            ? '仅复制到剪贴板，不落盘留痕'
                            : '包含完整对话、工具摘要与安全代码围栏',
                      ),
                      onTap: () => unawaited(
                        _copySessionMarkdown(
                          includeThinking: includeThinking,
                          closeSheetContext: sheetCtx,
                        ),
                      ),
                    ),
                    if (!isTemp)
                      GrassBagListTile(
                        leading: GrassBagSquircleIcon(
                          icon: CupertinoIcons.doc_text_fill,
                          color: t.ok,
                          size: 32,
                          iconSize: 15,
                        ),
                        title: Text(
                          '导出 .md 文件',
                          style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                        ),
                        subtitle: const Text('生成并分享 Markdown 文件'),
                        onTap: () {
                          Navigator.of(sheetCtx).pop();
                          unawaited(ctrl.exportActiveSession());
                        },
                      ),
                    GrassBagListTile(
                      leading: GrassBagSquircleIcon(
                        icon: CupertinoIcons.chevron_left_slash_chevron_right,
                        color: t.dusk,
                        size: 32,
                        iconSize: 15,
                      ),
                      title: Text(
                        '复制 JSON 记录',
                        style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                      ),
                      subtitle: const Text('包含轮次文本、工具状态与 Token 用量'),
                      onTap: () {
                        final snap = ref.read(appProvider);
                        final snapTemp = snap.isTemporaryChat;
                        final payload = {
                          if (!snapTemp) 'sessionId': snap.activeSessionId,
                          'title': snap.activeSession?.title ?? (snapTemp ? '临时聊天' : '新对话'),
                          'isTemporaryChat': snapTemp,
                          'workspace': snapTemp ? '临时沙箱' : snap.activeWorkspace,
                          'exportedAt': DateTime.now().toIso8601String(),
                          'turns': [
                            for (final turn in snap.turns)
                              {
                                'turnId': turn.turnId,
                                'status': turn.status,
                                'user': turn.userMessage?.text ?? '',
                                'assistant': turn.combinedAssistantProse,
                                'stepsCount': turn.steps.length,
                                if (turn.usage != null)
                                  'usage': {
                                    'inputTokens': turn.usage!.inputTokens,
                                    'outputTokens': turn.usage!.outputTokens,
                                    'cacheReadTokens': turn.usage!.cacheReadTokens,
                                    'cacheWriteTokens': turn.usage!.cacheWriteTokens,
                                  },
                              },
                          ],
                        };
                        final jsonText = const JsonEncoder.withIndent('  ').convert(payload);
                        Clipboard.setData(ClipboardData(text: jsonText));
                        Navigator.of(sheetCtx).pop();
                        ctrl.showToast(
                          snapTemp
                              ? '已复制 JSON（临时聊天不保存文件）'
                              : '已复制 JSON 记录',
                          tone: ToastTone.ok,
                        );
                      },
                    ),
                    if (!isTemp && !state.activeHost.directMode)
                      GrassBagListTile(
                        leading: GrassBagSquircleIcon(
                          icon: CupertinoIcons.archivebox_fill,
                          color: t.warn,
                          size: 32,
                          iconSize: 15,
                        ),
                        title: Text(
                          '导出会话归档 (ZIP)',
                          style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                        ),
                        subtitle: const Text('包含完整轮次日志、附件与子代理记录'),
                        onTap: () {
                          Navigator.of(sheetCtx).pop();
                          unawaited(ctrl.exportActiveSessionZip());
                        },
                      ),
                  ],
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<bool> _refreshFiles({String? path}) async {
    final s = ref.read(appProvider);
    final targetPath = path ??
        (_dirStack.isNotEmpty
            ? _dirStack.last.path
            : (s.workspaceCurrentPath.isEmpty ? '.' : s.workspaceCurrentPath));
    final seq = ++_fileLoadSeq;
    if (mounted) {
      setState(() {
        _loadingFiles = true;
        _loadingDirPath = path;
      });
    }
    try {
      final ok = await ref.read(appProvider.notifier).loadWorkspaceDirectory(path: targetPath);
      if (ok && mounted && seq == _fileLoadSeq && _dirStack.isNotEmpty) {
        setState(() => _dirStack.clear());
      }
      if (ok && mounted && seq == _fileLoadSeq) {
        _scrollBreadcrumbsToEnd(animate: false);
      }
      return ok;
    } finally {
      if (mounted && seq == _fileLoadSeq) {
        setState(() {
          _loadingFiles = false;
          _loadingDirPath = null;
        });
      }
    }
  }

  @override
  void initState() {
    super.initState();
    _tab = widget.initialTab.clamp(0, _tabLabels.length - 1);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        ref.read(appProvider.notifier).warmModelsDevCatalogInBackground();
      }
    });
    if (_tab == 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final s = ref.read(appProvider);
        if (s.workspaceFiles.isEmpty && s.connectionPhase == ConnectionPhase.connected) {
          unawaited(_refreshFiles());
        }
      });
    } else if (_tab == 1) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_refreshDiffs(ref.read(appProvider).activeDiffScope, silent: true));
      });
    } else if (_tab == 2) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        unawaited(_refreshTerminals());
      });
    }
  }

  Future<void> _refreshTerminals() async {
    final client = ref.read(appProvider.notifier).liveClient;
    final reqHostId = ref.read(appProvider).activeHostId;
    final reqSid = ref.read(appProvider).activeSessionId;
    final seq = ++_termLoadSeq;
    if (client == null) {
      if (mounted && (_liveTerminals.isNotEmpty || _loadingTerminals)) {
        setState(() {
          _liveTerminals = const [];
          _loadingTerminals = false;
        });
      }
      return;
    }
    if (mounted) setState(() => _loadingTerminals = true);
    try {
      final resp = await client.listTerminals(
        sessionId: (reqSid != null && !reqSid.startsWith('pending-session-')) ? reqSid : null,
      );
      if (!mounted ||
          seq != _termLoadSeq ||
          !identical(ref.read(appProvider.notifier).liveClient, client) ||
          ref.read(appProvider).activeHostId != reqHostId ||
          ref.read(appProvider).activeSessionId != reqSid) {
        return;
      }
      final raw = resp['terminals'] ?? resp['items'] ?? resp['list'];
      final list = raw is List
          ? raw
              .whereType<Map<Object?, Object?>>()
              .map((m) => m.map((k, v) => MapEntry(k.toString(), v)))
              .toList(growable: false)
          : const <Map<String, dynamic>>[];
      setState(() => _liveTerminals = list);
    } catch (_) {
      // Keep existing list on transient error
    } finally {
      if (mounted && seq == _termLoadSeq) setState(() => _loadingTerminals = false);
    }
  }

  Future<void> _closeRemoteTerminal(String termId) async {
    final client = ref.read(appProvider.notifier).liveClient;
    if (client == null || termId.isEmpty) return;
    final reqHostId = ref.read(appProvider).activeHostId;
    final reqSid = ref.read(appProvider).activeSessionId;
    try {
      await client.closeTerminal(
        termId,
        sessionId: (reqSid != null && !reqSid.startsWith('pending-session-')) ? reqSid : null,
      );
      if (!mounted ||
          !identical(ref.read(appProvider.notifier).liveClient, client) ||
          ref.read(appProvider).activeHostId != reqHostId) {
        return;
      }
      ref.read(appProvider.notifier).showToast('已关闭终端 $termId');
      await _refreshTerminals();
    } catch (_) {
      if (mounted) {
        ref.read(appProvider.notifier).showToast('关闭终端失败', tone: ToastTone.warn);
      }
    }
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    _breadcrumbScrollCtrl.dispose();
    _todoCtrl.dispose();
    _fileFilterCtrl.dispose();
    _commitMsgCtrl.dispose();
    super.dispose();
  }

  Future<void> _refreshGitStatus() async {
    final st = await ref.read(appProvider.notifier).getWorkspaceGitStatus();
    if (mounted) {
      setState(() => _gitStatus = st);
    }
  }

  Future<void> _refreshDiffs(String scope, {bool silent = false}) async {
    final seq = ++_diffLoadSeq;
    final showLoadingBar = !silent || ref.read(appProvider).workspaceDiffs.isEmpty;
    if (mounted && showLoadingBar) {
      setState(() {
        _loadingDiffs = true;
        _pendingDiffScope = scope;
      });
    }
    try {
      await Future.wait([
        ref.read(appProvider.notifier).refreshWorkspaceDiffs(silent: silent, scope: scope),
        _refreshGitStatus(),
      ]);
    } finally {
      if (mounted && seq == _diffLoadSeq) {
        setState(() {
          _loadingDiffs = false;
          _pendingDiffScope = null;
        });
      }
    }
  }

  int _prevTab = 0;

  void _selectTab(int i) {
    if (_tab == i) return;
    if (_scrollCtrl.hasClients) {
      _tabScrollOffsets[_tab] = _scrollCtrl.offset;
    }
    setState(() {
      _prevTab = _tab;
      _tab = i;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_scrollCtrl.hasClients) {
        final target = (_tabScrollOffsets[i] ?? 0.0).clamp(
          0.0,
          _scrollCtrl.position.maxScrollExtent,
        );
        if ((_scrollCtrl.offset - target).abs() > 1.0) {
          if (GrassBagMotion.reduceMotion(context)) {
            _scrollCtrl.jumpTo(target);
          } else {
            _scrollCtrl.animateTo(
              target,
              duration: GrassBagMotion.duration(context, const Duration(milliseconds: 170)),
              curve: Curves.easeOutCubic,
            );
          }
        }
      }
    });
    if (i == 0) {
      final s = ref.read(appProvider);
      if (s.workspaceFiles.isEmpty && s.connectionPhase == ConnectionPhase.connected) {
        unawaited(_refreshFiles());
      }
    } else if (i == 1) {
      unawaited(_refreshDiffs(ref.read(appProvider).activeDiffScope, silent: true));
    } else if (i == 2) {
      unawaited(_refreshTerminals());
    }
  }

  Future<void> _refreshActiveTab() async {
    final s = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    switch (_tab) {
      case 0:
        await _refreshFiles(path: s.workspaceCurrentPath.isEmpty ? '.' : s.workspaceCurrentPath);
      case 1:
        await _refreshDiffs(s.activeDiffScope);
      case 2:
        await Future.wait([
          _refreshTerminals(),
          ctrl.refreshJobs(silent: true),
        ]);
      case 3:
      case 4:
        await ctrl.probeAndRefreshHost(s.activeHostId);
      case 5:
        await ctrl.refreshSubagentsOnly();
    }
  }

  void _openFilePreview(BuildContext context, WorkspaceFileNode node) {
    showWorkspaceFilePreviewSheet(
      context,
      path: node.path,
      title: node.name,
      inlineContent: node.content,
    );
  }

  void _openDiffRecordSheet(BuildContext context, WorkspaceDiffRecord diff) {
    showDiffSheet(context, diff.path, record: diff);
  }

  void _openAddGoalSheet(BuildContext context, ChatSessionScope owner, {SessionGoalRecord? existing}) {
    showGrassBagSheet<void>(
      context,
      title: existing != null ? '编辑长期自主目标' : '设定长期自主目标',
      subtitle: '助手将围绕验收标准持续迭代直至全部通过',
      bodyBuilder: (ctx) => _AddGoalSheetBody(owner: owner, existing: existing),
    );
  }

  void _openSubagentPromptSheet(BuildContext context, SubagentItem sub) {
    final s = ref.read(appProvider);
    if (!s.isDshConnected) {
      ref.read(appProvider.notifier).showToast(
            '当前未连接到主机，无法向子代理发送补充指令',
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
          title: '放弃未发送的指令？',
          message: '关闭后当前已输入的子代理补充指令将被丢弃。',
          confirmLabel: '放弃内容',
          isDestructive: true,
        );
      },
      bodyBuilder: (ctx) => _SubagentPromptSheetBody(
        sub: sub,
        onDraftChanged: (dirty) => hasDraft = dirty,
      ),
    );
  }

  void _quoteFromWorkbenchAndReturn(String snippet, {String? sourceLabel}) {
    final trimmed = snippet.trim();
    if (trimmed.isEmpty) return;
    ref.read(appProvider.notifier).insertComposerQuote(
          trimmed,
          sourceLabel: sourceLabel,
        );
    GrassBagHaptics.selection();
    if (!widget.isTabletPane && mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    ref.listen<int>(
      appProvider.select((s) => s.workbenchTabSignal),
      (prev, next) {
        if (prev != next && mounted) {
          final target = ref.read(appProvider).requestedWorkbenchTab;
          if (target != null) {
            _selectTab(target.clamp(0, _tabLabels.length - 1));
          }
        }
      },
    );
    ref.listen<ConnectionPhase>(
      appProvider.select((s) => s.connectionPhase),
      (prev, next) {
        if (prev != ConnectionPhase.connected && next == ConnectionPhase.connected && mounted) {
          final cur = ref.read(appProvider);
          if (_tab == 0 && cur.workspaceFiles.isEmpty) {
            unawaited(_refreshFiles());
          } else if (_tab == 1 && cur.workspaceDiffs.isEmpty) {
            unawaited(_refreshDiffs(cur.activeDiffScope, silent: true));
          } else if (_tab == 2 && _liveTerminals.isEmpty) {
            unawaited(_refreshTerminals());
          }
        }
      },
    );
    ref.listen<String>(
      appProvider.select((s) => '${s.activeHostId}:${s.activeSessionId}:${s.activeWorkspace}'),
      (prev, next) {
        if (prev != null && prev != next && mounted) {
          _fileFilterCtrl.clear();
          setState(() {
            _dirStack.clear();
            _fileFilterQuery = '';
            _collapsedDiffPaths.clear();
            _tabScrollOffsets.clear();
            _liveTerminals = const [];
            _showAllTimelineSteps = false;
            _showAllTurnsUsage = false;
          });
          if (_tab == 2) {
            unawaited(_refreshTerminals());
          } else {
            final cur = ref.read(appProvider);
            if (cur.connectionPhase == ConnectionPhase.connected) {
              if (_tab == 0 && cur.workspaceFiles.isEmpty) {
                unawaited(ref.read(appProvider.notifier).loadWorkspaceDirectory(path: '.', silent: true));
              } else if (_tab == 1 && cur.workspaceDiffs.isEmpty) {
                unawaited(ref.read(appProvider.notifier).refreshWorkspaceDiffs(scope: cur.activeDiffScope));
              }
            }
          }
        }
      },
    );
    // Narrow tab-aware subscription: 4Hz `sessionTelemetry` is isolated inside
    // `_WorkbenchTelemetryCard` & Tab 4 (`轨迹`) so Files / Diffs / Terminal / Progress / Subagents
    // NEVER rebuild 4x/sec or re-parse diffs while the assistant is streaming!
    ref.watch(
      appProvider.select(
        (s) {
          final host = s.activeHost;
          final activeSess = s.activeSession;
          return (
            glassTier: s.glassTier,
            activeHostId: s.activeHostId,
            hostName: host.name,
            activeSessionId: s.activeSessionId,
            hasActiveSession: activeSess != null,
            activeSessionTitle: activeSess?.title,
            isTemporaryChat: s.isTemporaryChat,
            temporaryChatCwd: s.temporaryChatCwd,
            isStreaming: s.isStreaming,
            planMode: s.planMode,
            activeWorkspace: s.activeWorkspaceDisplayName,
            diffsBadgeCount: s.workspaceDiffs.length,
            progressBadgeCount: s.todos.where((e) => !e.done).length +
                s.goals.where((g) => !g.isCompleted).length,
            subagentsBadgeCount: s.subagents.length,
            tabPayload: switch (_tab) {
              0 => (
                  s.workspaceFiles,
                  s.workspaceCurrentPath,
                  s.turns.length,
                  s.isStreaming
                      ? -1
                      : s.turns.fold<int>(0, (acc, turn) => acc + turn.deliverables.length),
                  s.connectionPhase,
                ),
              1 => (s.workspaceDiffs, s.activeDiffScope, s.connectionPhase),
              2 => (s.jobs, s.connectionPhase),
              3 => (s.todos, s.goals, s.connectionPhase),
              // Tab 4 (`轨迹`) isolates `s.turns` & `sessionTelemetry` inside a dedicated leaf
              // Consumer below so streaming tokens NEVER rebuild the whole Workbench page!
              4 => s.connectionPhase,
              5 => (s.subagents, s.teamMode, s.connectionPhase),
              _ => (s.subagents, s.teamMode, s.connectionPhase),
            },
          );
        },
      ),
    );
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final host = state.activeHost;
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final headerTop = metrics.headerTopOffset;
    final botPad = metrics.bottomSafeInset;
    final tabletImeBot = widget.isTabletPane ? MediaQuery.viewInsetsOf(context).bottom : 0.0;
    final body = ListView(
      controller: _scrollCtrl,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      physics: const BouncingScrollPhysics(parent: AlwaysScrollableScrollPhysics()),
      padding: EdgeInsets.fromLTRB(
        16,
        widget.isTabletPane
            ? metrics.contentTopClearance + 2.0
            : metrics.contentTopClearance + 6.0,
        16,
        36 + botPad + tabletImeBot,
      ),
      children: [
        RepaintBoundary(
          child: _WorkbenchTelemetryCard(
            isTimelineTab: _tab == 4,
            onOpenDiffs: () => _selectTab(1),
            onOpenTimeline: () => _selectTab(4),
          ),
        ),
        if (state.activeSession != null) ...[
          const SizedBox(height: 10),
          if (state.isTemporaryChat)
            Row(
              children: [
                Expanded(
                  child: _LiquidGlassActionPill(
                    label: '导出 Markdown',
                    icon: CupertinoIcons.doc_text,
                    height: 36,
                    accentForeground: true,
                    onTap: () => _showQuickExportAndShareSheet(context),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _LiquidGlassActionPill(
                    label: '结束临时聊天',
                    icon: CupertinoIcons.trash,
                    height: 36,
                    destructive: true,
                    onTap: () async {
                      if (!state.isEmptyChat) {
                        final ok = await showGrassBagConfirmDialog(
                          context,
                          title: '结束临时聊天并清理？',
                          message: '退出后将立即销毁本机与 DSH 主机的对话记录、附件及临时沙箱目录。',
                          confirmLabel: '结束并清理',
                          isDestructive: true,
                        );
                        if (ok != true || !context.mounted) return;
                      }
                      ctrl.exitTemporaryChat();
                      if (!widget.isTabletPane && Navigator.of(context).canPop()) {
                        Navigator.of(context).pop();
                      }
                    },
                  ),
                ),
              ],
            )
          else
            Row(
              children: [
                Expanded(
                  child: _LiquidGlassActionPill(
                    label: '重命名对话',
                    icon: CupertinoIcons.pencil,
                    height: 34,
                    onTap: () {
                      final active = ref.read(appProvider).activeSession;
                      if (active != null) {
                        showRenameSessionSheet(context, ref, active);
                      }
                    },
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _LiquidGlassActionPill(
                    label: _forking ? '分支中…' : '分支副本',
                    icon: CupertinoIcons.arrow_branch,
                    height: 34,
                    enabled: !state.isStreaming && !_forking,
                    onTap: (state.isStreaming || _forking)
                        ? null
                        : () async {
                            final navigator = Navigator.of(context);
                            setState(() => _forking = true);
                            try {
                              final ok = await ctrl.forkActiveSession();
                              if (ok && mounted && !widget.isTabletPane) {
                                navigator.pop();
                              }
                            } finally {
                              if (mounted) setState(() => _forking = false);
                            }
                          },
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _LiquidGlassActionPill(
                    label: '导出 MD',
                    icon: CupertinoIcons.doc_text,
                    height: 34,
                    accentForeground: true,
                    onTap: () => _showQuickExportAndShareSheet(context),
                  ),
                ),
              ],
            ),
        ],
        const SizedBox(height: 12),

        // Real Kyant0 Liquid Glass scrollable segmented tab bar with live counts!
        GrassBagSegmentedControl(
          labels: [
            '文件',
            state.workspaceDiffs.isNotEmpty ? '改动 ${state.workspaceDiffs.length}' : '改动',
            '终端',
            () {
              final n = state.todos.where((e) => !e.done).length +
                  state.goals.where((g) => !g.isCompleted).length;
              return n > 0 ? '进度 $n' : '进度';
            }(),
            '轨迹',
            state.subagents.isNotEmpty ? '子代理 ${state.subagents.length}' : '子代理',
          ],
          selectedIndex: _tab,
          tier: state.glassTier,
          height: 38,
          onSelected: _selectTab,
        ),
        const SizedBox(height: 8),

        GrassBagDirectionalTabSwitcher(
          direction: _tab >= _prevTab ? 1 : -1,
          duration: const Duration(milliseconds: 175),
          child: KeyedSubtree(
            key: ValueKey('workbench-tab-$_tab'),
            child: switch (_tab) {
              0 => _buildFilesTab(context, state, ctrl, t),
              1 => _buildDiffsTab(context, state, t),
              2 => _buildTerminalTab(context, state, ctrl, t),
              3 => _buildProgressTab(context, state, ctrl, t),
              4 => RepaintBoundary(
                  child: Consumer(
                    builder: (ctx, tabRef, _) {
                      tabRef.watch(
                        appProvider.select(
                          (s) {
                            final lastTurn = s.turns.isEmpty ? null : s.turns.last;
                            return (
                              turnsLen: s.turns.length,
                              lastTurnId: lastTurn?.turnId,
                              lastTurnStatus: lastTurn?.status,
                              lastTurnStepCount: lastTurn?.steps.length ?? 0,
                              lastTurnTokens: (lastTurn?.usage?.inputTokens ?? 0) +
                                  (lastTurn?.usage?.outputTokens ?? 0),
                              contextBreakdown: s.contextBreakdown,
                              sessionTelemetry: s.sessionTelemetry,
                              contextPct: s.contextPct,
                              contextUsedK: s.contextUsedK,
                              contextMaxK: s.contextMaxK,
                              isStreaming: s.isStreaming,
                              modelName: s.modelName,
                              modelEffort: s.modelEffort,
                              allowedPrefixes: s.sessionAllowedCommandPrefixes,
                            );
                          },
                        ),
                      );
                      return _buildTimelineTab(ctx, tabRef.read(appProvider), ctrl, t);
                    },
                  ),
                ),
              _ => _buildSubagentsTab(context, state, ctrl, t),
            },
          ),
        ),
      ],
    );

    final listBody = RefreshIndicator.adaptive(
      edgeOffset: widget.isTabletPane ? 0 : topPad + 72,
      color: t.primary,
      onRefresh: _refreshActiveTab,
      child: body,
    );

    if (widget.isTabletPane) {
      return Container(
        width: widget.paneWidth,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Color.lerp(t.sidebarDocked, Colors.white, t.isDark ? 0.028 : 0.34)!,
              t.sidebarDocked,
            ],
          ),
          border: Border(left: BorderSide(color: t.sep, width: 0.5)),
        ),
        child: GrassBagScrollProgressHost(
          builder: (context, scrollProgress) => Stack(
            children: [
              Positioned.fill(
                child: listBody,
              ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: GrassBagScrollEdgeMist(
                  tier: state.glassTier,
                  topPad: topPad,
                  scrollProgressListenable: scrollProgress,
                ),
              ),
              if (metrics.isMacOs)
                const Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: GbMacTitlebarStrip(height: 28),
                ),
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: Padding(
                  padding: EdgeInsets.fromLTRB(14, headerTop, 12, 10),
                  child: SizedBox(
                    height: 44,
                    child: GrassBagGlassBarLayer(
                      tier: state.glassTier,
                      child: Row(
                        children: [
                          GrassBagGlass(
                            tier: state.glassTier,
                            borderRadius: 999,
                            height: 40,
                            useOwnLayer: false,
                            padding: const EdgeInsets.symmetric(horizontal: 14),
                            alignment: Alignment.center,
                            child: Text(
                              '工作台',
                              style: TextStyle(
                                fontSize: 14.5,
                                fontWeight: FontWeight.w600,
                                letterSpacing: -0.2,
                                color: t.text,
                              ),
                            ),
                          ),
                          const Spacer(),
                          GrassBagGlassCircleButton(
                            icon: CupertinoIcons.share,
                            tooltip: '导出 Markdown',
                            size: 40,
                            iconSize: 16,
                            iconColor: t.text,
                            tier: state.glassTier,
                            useOwnLayer: false,
                            onTap: () => _showQuickExportAndShareSheet(context),
                          ),
                          const SizedBox(width: 8),
                          GrassBagGlassPillButton(
                            tier: state.glassTier,
                            height: 40,
                            padding: const EdgeInsets.symmetric(horizontal: 12),
                            useOwnLayer: false,
                            onTap: widget.onOpenTerminal,
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  CupertinoIcons.chevron_left_slash_chevron_right,
                                  size: 14,
                                  color: t.primary,
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  '终端',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w600,
                                    color: t.primary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          GrassBagGlassCircleButton(
                            icon: CupertinoIcons.sidebar_right,
                            tooltip: '收起工作台',
                            size: 40,
                            iconSize: 17,
                            iconColor: t.primary,
                            tier: state.glassTier,
                            useOwnLayer: false,
                            onTap: () => widget.onClose?.call(),
                          ),
                        ],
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

    final canUnwindFilesOnBack = _tab == 0 &&
        (_fileFilterQuery.isNotEmpty ||
            _dirStack.isNotEmpty ||
            state.workspaceCurrentPath.isNotEmpty);
    void unwindOrPop() {
      if (canUnwindFilesOnBack) {
        if (_fileFilterQuery.isNotEmpty) {
          _fileFilterCtrl.clear();
          setState(() => _fileFilterQuery = '');
          return;
        }
        if (_dirStack.isNotEmpty) {
          setState(() => _dirStack.removeLast());
          return;
        }
        final rel = state.workspaceCurrentPath;
        if (rel.isNotEmpty) {
          final idx = rel.lastIndexOf('/');
          final parent = idx > 0 ? rel.substring(0, idx) : '.';
          unawaited(_refreshFiles(path: parent));
          return;
        }
      }
      Navigator.of(context).pop();
    }
    return PopScope(
      canPop: !canUnwindFilesOnBack,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        unwindOrPop();
      },
      child: GrassBagGlassPage(
        child: Scaffold(
          backgroundColor: Colors.transparent,
          body: GrassBagScrollProgressHost(
            builder: (context, scrollProgress) => Stack(
              children: [
                Positioned.fill(
                  child: listBody,
                ),
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: GrassBagUnifiedHeader(
                    title: state.isTemporaryChat ? '临时聊天详情' : '对话详情',
                    subtitle: state.isTemporaryChat
                        ? '${host.name} · 临时沙箱'
                        : (state.activeWorkspaceDisplayName.isNotEmpty
                            ? '${host.name} · ${state.activeWorkspaceDisplayName}'
                            : host.name),
                    tier: state.glassTier,
                    scrollProgressListenable: scrollProgress,
                    onBack: () => Navigator.of(context).pop(),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        GrassBagGlassCircleButton(
                          icon: CupertinoIcons.share,
                          tooltip: '导出 Markdown',
                          iconSize: 17,
                          iconColor: t.text,
                          tier: state.glassTier,
                          useOwnLayer: false,
                          onTap: () => _showQuickExportAndShareSheet(context),
                        ),
                        const SizedBox(width: 6),
                        GrassBagGlassCircleButton(
                          icon: CupertinoIcons.chevron_left_slash_chevron_right,
                          tooltip: '打开终端',
                          iconSize: 18,
                          iconColor: t.primary,
                          tier: state.glassTier,
                          useOwnLayer: false,
                          onTap: widget.onOpenTerminal,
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
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 0: 文件 (Navigable Directory Tree + Deliverables)
  // ---------------------------------------------------------------------------
  Widget _buildFilesTab(
    BuildContext context,
    GrassBagAppState state,
    GrassBagController ctrl,
    GrassBagTokens t,
  ) {
    final currentNodes = _dirStack.isEmpty ? state.workspaceFiles : _dirStack.last.children;
    final rawRoot = state.isTemporaryChat
        ? (state.temporaryChatCwd?.trim().isNotEmpty == true
            ? state.temporaryChatCwd!.trim()
            : '临时沙箱')
        : (state.activeSession?.cwd ??
            state.activeWorkspaceItem?.path ??
            (state.activeWorkspaceDisplayName.isEmpty
                ? '当前工作区'
                : state.activeWorkspaceDisplayName));
    final shortRoot = rawRoot.replaceFirst(RegExp(r'^/(?:Users|home)/[^/]+/'), '~/');
    final relPath = state.workspaceCurrentPath;

    final liveDeliverables = [
      for (final turn in state.turns) ...turn.deliverables,
    ];

    void clearFileFilter() {
      if (_fileFilterQuery.isNotEmpty || _fileFilterCtrl.text.isNotEmpty) {
        _fileFilterCtrl.clear();
        _fileFilterQuery = '';
      }
    }

    void goParent() {
      clearFileFilter();
      if (_dirStack.isNotEmpty) {
        setState(() => _dirStack.removeLast());
        return;
      }
      if (relPath.isNotEmpty) {
        final idx = relPath.lastIndexOf('/');
        final parent = idx > 0 ? relPath.substring(0, idx) : '.';
        unawaited(_refreshFiles(path: parent));
      }
    }

    final filterQ = _fileFilterQuery.trim().toLowerCase();
    List<WorkspaceFileNode> collectRecursiveMatches(List<WorkspaceFileNode> roots, String q) {
      final results = <WorkspaceFileNode>[];
      final seenPaths = <String>{};
      void walk(List<WorkspaceFileNode> list) {
        for (final node in list) {
          if (node.name.toLowerCase().contains(q) || node.path.toLowerCase().contains(q)) {
            if (seenPaths.add(node.path)) {
              results.add(node);
            }
          }
          if (node.isDir && node.children.isNotEmpty) {
            walk(node.children);
          }
        }
      }
      walk(roots);
      return results;
    }

    final filteredNodes = filterQ.isEmpty
        ? currentNodes
        : collectRecursiveMatches(currentNodes, filterQ);

    // Cross-reference Git modified files with exact workspace-relative path matching
    // (never fuzzy suffix matching, so root README.md/pubspec.yaml never inherits subpackage diffs!).
    final wsRootNorm = rawRoot
        .trim()
        .replaceAll('\\', '/')
        .replaceFirst(RegExp(r'/+$'), '');
    final isWinWsRoot = RegExp(r'^[a-zA-Z]:/').hasMatch(wsRootNorm);
    String normRelPath(String rawPath) {
      var p = rawPath.trim().replaceAll('\\', '/');
      if (wsRootNorm.isNotEmpty) {
        if ((wsRootNorm.startsWith('/') || wsRootNorm.startsWith('//')) &&
            p.startsWith('$wsRootNorm/')) {
          p = p.substring(wsRootNorm.length + 1);
        } else if (isWinWsRoot &&
            p.length > wsRootNorm.length + 1 &&
            p.substring(0, wsRootNorm.length + 1).toLowerCase() ==
                '${wsRootNorm.toLowerCase()}/') {
          p = p.substring(wsRootNorm.length + 1);
        }
      }
      return p.replaceFirst(RegExp(r'^\./+'), '').replaceFirst(RegExp(r'^/+'), '');
    }

    final diffByNormPath = <String, WorkspaceDiffRecord>{};
    for (final d in state.workspaceDiffs) {
      diffByNormPath[normRelPath(d.path)] = d;
    }
    WorkspaceDiffRecord? diffForNode(WorkspaceFileNode node) {
      if (node.isDir || diffByNormPath.isEmpty) return null;
      return diffByNormPath[normRelPath(node.path)];
    }

    final relSegs = relPath.split('/').where((s) => s.isNotEmpty).toList();
    final stackSegs = _dirStack.map((d) => d.name).toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Clickable multi-segment path breadcrumbs (with inline compact back button)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(
            children: [
              if (_dirStack.isNotEmpty || relPath.isNotEmpty) ...[
                Tooltip(
                  message: '返回上一级',
                  child: GrassBagSpringTap(
                    pressedScale: 0.90,
                    haptic: true,
                    onTap: goParent,
                    child: GrassBagFresnelGlassSurface(
                      isCircle: true,
                      innerWell: true,
                      interactive: true,
                      width: 30,
                      height: 30,
                      alignment: Alignment.center,
                      child: Icon(CupertinoIcons.chevron_back, size: 13.5, color: t.primary),
                    ),
                  ),
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: SingleChildScrollView(
                  controller: _breadcrumbScrollCtrl,
                  scrollDirection: Axis.horizontal,
                  physics: const BouncingScrollPhysics(),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      GrassBagSpringTap(
                        pressedScale: 0.95,
                        onTap: () {
                          clearFileFilter();
                          if (_dirStack.isNotEmpty) setState(() => _dirStack.clear());
                          if (relPath.isNotEmpty) unawaited(_refreshFiles(path: '.'));
                        },
                        child: GrassBagFresnelGlassSurface(
                          isPill: true,
                          innerWell: true,
                          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(CupertinoIcons.folder_fill, size: 11.5, color: t.primary),
                              const SizedBox(width: 4),
                              Text(
                                shortRoot,
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 11.2,
                                  fontWeight: FontWeight.w600,
                                  color: t.primary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      for (var i = 0; i < relSegs.length; i++) ...[
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 3),
                          child: Icon(CupertinoIcons.chevron_right, size: 10, color: t.text3),
                        ),
                        GrassBagSpringTap(
                          pressedScale: 0.95,
                          onTap: () {
                            if (_dirStack.isNotEmpty) setState(() => _dirStack.clear());
                            final target = relSegs.sublist(0, i + 1).join('/');
                            if (target != relPath) unawaited(_refreshFiles(path: target));
                          },
                          child: GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4.5),
                            child: Text(
                              relSegs[i],
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11.2,
                                fontWeight: (i == relSegs.length - 1 && stackSegs.isEmpty)
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                                color: (i == relSegs.length - 1 && stackSegs.isEmpty)
                                    ? t.text
                                    : t.text2,
                              ),
                            ),
                          ),
                        ),
                      ],
                      for (var i = 0; i < stackSegs.length; i++) ...[
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 3),
                          child: Icon(CupertinoIcons.chevron_right, size: 10, color: t.text3),
                        ),
                        GrassBagSpringTap(
                          pressedScale: 0.95,
                          onTap: () {
                            if (i < _dirStack.length - 1) {
                              setState(() => _dirStack.removeRange(i + 1, _dirStack.length));
                            }
                          },
                          child: GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4.5),
                            child: Text(
                              stackSegs[i],
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11.2,
                                fontWeight: i == stackSegs.length - 1
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                                color: i == stackSegs.length - 1 ? t.text : t.text2,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 6),
              if (!state.activeHost.directMode) ...[
                GrassBagSpringTap(
                  enablePointerGlow: false,
                  haptic: true,
                  onTap: () => _showCreateWorkspaceFileSheet(context),
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    interactive: true,
                    padding: const EdgeInsets.symmetric(horizontal: 9.5, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.add, size: 12.5, color: t.primary),
                        const SizedBox(width: 3),
                        Text(
                          '新建',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                GrassBagSpringTap(
                  enablePointerGlow: false,
                  haptic: true,
                  onTap: () => showLivePortPreviewSheet(context),
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    interactive: true,
                    padding: const EdgeInsets.symmetric(horizontal: 9.5, vertical: 6),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(CupertinoIcons.globe, size: 12.5, color: t.ok),
                        const SizedBox(width: 3),
                        Text(
                          '预览',
                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.ok),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
              ],
              GrassBagSpringTap(
                enabled: !_loadingFiles,
                enablePointerGlow: false,
                haptic: true,
                onTap: () => unawaited(_refreshFiles()),
                child: GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  interactive: !_loadingFiles,
                  tintColor: t.primarySoft,
                  padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 6),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_loadingFiles)
                        GrassBagActivityIndicator(radius: 6, color: t.primary)
                      else
                        Icon(CupertinoIcons.refresh, size: 12.5, color: t.primary),
                      const SizedBox(width: 4),
                      Text(
                        '刷新',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        if (state.isDshConnected || currentNodes.length > 3 || _fileFilterQuery.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: GrassBagGlassSearchBar(
              controller: _fileFilterCtrl,
              placeholder: '搜索文件或子目录 (${currentNodes.length})…',
              tier: state.glassTier,
              onChanged: (v) => setState(() => _fileFilterQuery = v),
            ),
          ),
        GrassBagGroupedSection(
          dividerIndent: 60,
          children: filteredNodes.isEmpty
              ? [
                  if (_loadingFiles)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 24),
                      child: Center(child: GrassBagActivityIndicator(color: t.primary)),
                    )
                  else if (currentNodes.isNotEmpty && filterQ.isNotEmpty)
                    GrassBagListTile(
                      leading: GrassBagSquircleIcon(
                        icon: CupertinoIcons.search,
                        color: t.text3,
                        size: 34,
                        iconSize: 16,
                      ),
                      title: Text('未找到包含「$_fileFilterQuery」的文件'),
                      subtitle: const Text('轻点清除筛选条件'),
                      onTap: () {
                        _fileFilterCtrl.clear();
                        setState(() => _fileFilterQuery = '');
                      },
                    )
                  else if (state.connectionPhase != ConnectionPhase.connected)
                    GrassBagListTile(
                      leading: GrassBagSquircleIcon(
                        icon: CupertinoIcons.wifi_exclamationmark,
                        color: t.warn,
                        size: 34,
                        iconSize: 16,
                      ),
                      title: const Text('尚未连接到 DSH 主机'),
                      subtitle: const Text('连接在线主机后即可浏览工作区文件与代码改动'),
                      trailing: Text('重试', style: TextStyle(fontSize: 12, color: t.primary)),
                      onTap: () => ctrl.probeAndRefreshHost(state.activeHostId),
                    )
                  else ...[
                    GrassBagListTile(
                      leading: GrassBagSquircleIcon(
                        icon: CupertinoIcons.folder,
                        color: t.text3,
                        size: 34,
                        iconSize: 16,
                      ),
                      title: Text(
                        state.isTemporaryChat ? '当前临时沙箱目录为空' : '当前目录为空或尚未加载',
                      ),
                      subtitle: Text(
                        state.isTemporaryChat
                            ? '生成的文件显示在此。退出时会请求主机清理，主机仍可能留存。'
                            : '点按刷新从 DSH 工作区读取文件列表',
                      ),
                      trailing: Text('刷新', style: TextStyle(fontSize: 12, color: t.primary)),
                      onTap: () => unawaited(_refreshFiles(path: relPath.isEmpty ? '.' : relPath)),
                    ),
                  ],
                ]
              : [
                  for (final node in filteredNodes)
                    () {
                      final nodeDiff = diffForNode(node);
                      final fKind = node.isDir ? null : classifyPreviewFile(node.path);
                      final iconColor = node.isDir
                          ? t.primary
                          : switch (fKind) {
                              PreviewFileKind.rasterImage || PreviewFileKind.svg => t.ok,
                              PreviewFileKind.markdown || PreviewFileKind.html => t.primary,
                              PreviewFileKind.archive => t.warn,
                              PreviewFileKind.office || PreviewFileKind.pdf => t.err,
                              PreviewFileKind.audio || PreviewFileKind.video => t.primaryHi,
                              PreviewFileKind.json ||
                              PreviewFileKind.csv ||
                              PreviewFileKind.xml =>
                                t.warn,
                              PreviewFileKind.binary => t.text3,
                              _ => t.dusk,
                            };
                      void openNode() {
                        if (node.isDir) {
                          if (_fileFilterQuery.isNotEmpty) {
                            _fileFilterCtrl.clear();
                            _fileFilterQuery = '';
                          }
                          if (node.children.isNotEmpty) {
                            setState(() => _dirStack.add(node));
                            _scrollBreadcrumbsToEnd();
                          } else {
                            unawaited(_refreshFiles(path: node.path));
                          }
                        } else {
                          _openFilePreview(context, node);
                        }
                      }

                      void citeNodePath() {
                        ref.read(appProvider.notifier).insertComposerReference(node.path);
                        final sz = MediaQuery.sizeOf(context);
                        final isSplit = (sz.width >= 840 && sz.height >= 480) ||
                            (sz.width >= 680 && sz.height >= 640);
                        if (!isSplit && Navigator.of(context).canPop()) {
                          Navigator.of(context).pop();
                        }
                      }

                      final tile = GrassBagListTile(
                        leading: GrassBagSquircleIcon(
                          icon: node.isDir
                              ? CupertinoIcons.folder_fill
                              : previewFileIcon(node.path),
                          color: iconColor,
                          size: 34,
                          iconSize: 16,
                        ),
                        title: Text(
                          node.isDir ? '${node.name}/' : node.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13.5, fontFamily: 'monospace'),
                        ),
                        subtitle: Text(
                          node.subtitle.isEmpty ? node.path : node.subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (nodeDiff != null) ...[
                              Tooltip(
                                message: '点击直接查看此文件 Diff',
                                child: GrassBagSpringTap(
                                  pressedScale: 0.90,
                                  borderRadius: 999,
                                  enablePointerGlow: false,
                                  haptic: true,
                                  onTap: () => showDiffSheet(
                                    context,
                                    nodeDiff.path,
                                    record: nodeDiff,
                                  ),
                                  child: GrassBagFresnelGlassSurface(
                                    isPill: true,
                                    innerWell: true,
                                    interactive: true,
                                    tintColor: nodeDiff.summary == '新增'
                                        ? t.okSoft
                                        : (nodeDiff.summary == '已删除' ? t.errSoft : t.warnSoft),
                                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                                    child: Text(
                                      nodeDiff.summary == '新增'
                                          ? 'A +${nodeDiff.added}'
                                          : (nodeDiff.summary == '已删除'
                                              ? 'D -${nodeDiff.removed}'
                                              : (nodeDiff.added > 0 && nodeDiff.removed > 0
                                                  ? 'M +${nodeDiff.added} -${nodeDiff.removed}'
                                                  : (nodeDiff.removed > 0
                                                      ? 'M -${nodeDiff.removed}'
                                                      : 'M +${nodeDiff.added}'))),
                                      style: TextStyle(
                                        fontFamily: 'monospace',
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w700,
                                        color: nodeDiff.summary == '新增'
                                            ? t.ok
                                            : (nodeDiff.summary == '已删除' ? t.err : t.warn),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 4),
                            ],
                            if (_loadingFiles && _loadingDirPath == node.path)
                              Padding(
                                padding: const EdgeInsets.only(right: 4),
                                child: GrassBagActivityIndicator(radius: 7, color: t.primary),
                              ),
                            if (!node.isDir)
                              Tooltip(
                                message: '引用到输入框',
                                child: GrassBagSpringTap(
                                  pressedScale: 0.88,
                                  enablePointerGlow: false,
                                  haptic: true,
                                  onTap: citeNodePath,
                                  child: SizedBox(
                                    width: 34,
                                    height: 34,
                                    child: Center(
                                      child: Icon(
                                        CupertinoIcons.at,
                                        size: 14,
                                        color: t.primary,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        showChevron: true,
                        onTap: openNode,
                      );

                      return GrassBagGlassLongPressTrigger(
                        tier: state.glassTier,
                        anticipationBorderRadius: 18.0,
                        liftedBuilder: (_) => DecoratedBox(
                          decoration: ShapeDecoration(
                            color: t.isDark
                                ? t.cardSolid.withValues(alpha: 0.94)
                                : Colors.white.withValues(alpha: 0.96),
                            shape: RoundedSuperellipseBorder(
                              borderRadius: BorderRadius.circular(18),
                            ),
                          ),
                          child: IgnorePointer(child: tile),
                        ),
                        menuBuilder: (_) => GrassBagLongPressMenuSpec(
                          headerTitle: node.isDir ? '${node.name}/' : node.name,
                          headerSubtitle: node.path,
                          items: [
                            GrassBagContextMenuItem(
                              label: node.isDir ? '打开目录' : '预览文件',
                              icon: node.isDir
                                  ? CupertinoIcons.folder_open
                                  : CupertinoIcons.doc_text_search,
                              onTap: openNode,
                            ),
                            if (!node.isDir &&
                                !state.activeHost.directMode &&
                                fKind != PreviewFileKind.binary &&
                                fKind != PreviewFileKind.rasterImage &&
                                fKind != PreviewFileKind.archive &&
                                fKind != PreviewFileKind.pdf &&
                                fKind != PreviewFileKind.office &&
                                fKind != PreviewFileKind.audio &&
                                fKind != PreviewFileKind.video)
                              GrassBagContextMenuItem(
                                label: '内联编辑代码',
                                icon: CupertinoIcons.pencil,
                                accentColor: t.primary,
                                onTap: () => showWorkspaceFilePreviewSheet(
                                  context,
                                  path: node.path,
                                  title: node.name,
                                  initialEditMode: true,
                                ),
                              ),
                            if (nodeDiff != null)
                              GrassBagContextMenuItem(
                                label: '查看改动 (Diff)',
                                subtitle: '+${nodeDiff.added}  -${nodeDiff.removed}',
                                icon: CupertinoIcons.doc_text_viewfinder,
                                accentColor: t.warn,
                                onTap: () => showDiffSheet(
                                  context,
                                  nodeDiff.path,
                                  record: nodeDiff,
                                ),
                              ),
                            GrassBagContextMenuItem(
                              label: '引用到输入框',
                              subtitle: '@${node.path}',
                              icon: CupertinoIcons.at,
                              accentColor: t.primary,
                              onTap: citeNodePath,
                            ),
                            GrassBagContextMenuItem(
                              label: '复制路径',
                              icon: CupertinoIcons.doc_on_doc,
                              dividerBefore: true,
                              onTap: () {
                                Clipboard.setData(ClipboardData(text: node.path));
                                ctrl.showToast('已复制路径', tone: ToastTone.ok);
                              },
                            ),
                            if (!node.isDir && GrassBagNativeBridge.instance.hasNativeChannel)
                              GrassBagContextMenuItem(
                                label: '导出 / 分享原文件',
                                icon: CupertinoIcons.share,
                                onTap: () async {
                                  final bytes = await ctrl.readWorkspaceFileBytes(node.path);
                                  if (bytes == null || bytes.isEmpty) {
                                    ctrl.showToast('读取原文件失败或文件为空', tone: ToastTone.warn);
                                    return;
                                  }
                                  await GrassBagNativeBridge.instance.shareFileBytes(
                                    bytes: bytes,
                                    filename: node.name,
                                  );
                                },
                              ),
                            if (!state.activeHost.directMode) ...[
                              GrassBagContextMenuItem(
                                label: '重命名',
                                icon: CupertinoIcons.textbox,
                                onTap: () => _showRenameWorkspaceNodeSheet(context, node),
                              ),
                              GrassBagContextMenuItem(
                                label: node.isDir ? '删除目录' : '删除文件',
                                icon: CupertinoIcons.trash,
                                destructive: true,
                                dividerBefore: true,
                                onTap: () async {
                                  final ok = await showGrassBagConfirmDialog(
                                    context,
                                    title: '删除「${node.name}」？',
                                    message: node.isDir
                                        ? '将递归删除目录 ${node.path} 及其内部全部文件，此操作不可撤销。'
                                        : '将删除工作区文件 ${node.path}，此操作不可撤销。',
                                    confirmLabel: '确认删除',
                                    isDestructive: true,
                                  );
                                  if (ok && mounted) {
                                    await ctrl.mutateWorkspaceFile(
                                      action: 'delete',
                                      path: node.path,
                                    );
                                  }
                                },
                              ),
                            ],
                          ],
                        ),
                        child: tile,
                      );
                    }(),
                ],
        ),
        if (liveDeliverables.isNotEmpty) ...[
          const SizedBox(height: 14),
          GrassBagGroupedSection(
            header: '本轮生成产物 (${liveDeliverables.length})',
            dividerIndent: 58,
            children: [
              for (final d in liveDeliverables)
                GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: CupertinoIcons.doc_richtext,
                    color: t.ok,
                    size: 34,
                    iconSize: 16,
                  ),
                  title: Text(
                    (d['name'] ?? d['path'] ?? '产物').toString(),
                    style: const TextStyle(fontSize: 13.5),
                  ),
                  subtitle: Text(
                    '${d['note'] ?? ''} ${d['size'] ?? ''}'.trim(),
                  ),
                  trailing: Text(
                    '预览 ›',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                  ),
                  onTap: () => showDeliverablePreviewSheet(
                    context,
                    ref,
                    name: (d['name'] ?? d['path'] ?? '产物').toString(),
                    path: d['path']?.toString(),
                    subtitle: (d['note'] ?? '工作区文件').toString(),
                    sizeLabel: (d['size'] ?? '').toString(),
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 1: 改动 (Full Unified Syntax-Colored Diff Viewer + Scope Filter)
  // ---------------------------------------------------------------------------
  Widget _buildDiffsTab(BuildContext context, GrassBagAppState state, GrassBagTokens t) {
    final diffScope = state.activeDiffScope;
    const scopes = [
      ('uncommitted', '全部未提交'),
      ('unstaged', '未暂存'),
      ('staged', '已暂存'),
    ];
    final scopeBar = Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              physics: const BouncingScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(4, 0, 8, 0),
              child: Row(
                children: [
                  for (final item in scopes) ...[
                    Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: GrassBagFilterChip(
                        label: item.$2,
                        selected: (_pendingDiffScope ?? diffScope) == item.$1,
                        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5.5),
                        fontSize: 11.5,
                        onTap: () {
                          if ((_pendingDiffScope ?? diffScope) == item.$1 && !_loadingDiffs) return;
                          unawaited(_refreshDiffs(item.$1));
                        },
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(width: 6),
          GrassBagSpringTap(
            enabled: !_loadingDiffs,
            enablePointerGlow: false,
            haptic: true,
            onTap: () => unawaited(_refreshDiffs(diffScope)),
            child: GrassBagFresnelGlassSurface(
              isPill: true,
              innerWell: true,
              interactive: !_loadingDiffs,
              tintColor: t.primarySoft,
              padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (_loadingDiffs)
                    GrassBagActivityIndicator(radius: 6, color: t.primary)
                  else
                    Icon(CupertinoIcons.refresh, size: 12.5, color: t.primary),
                  const SizedBox(width: 4),
                  Text('刷新', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary)),
                ],
              ),
            ),
          ),
        ],
      ),
    );

    if (state.workspaceDiffs.isEmpty) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!state.activeHost.directMode) _buildGitToolbarAndCheckpointsHeader(context, state, t),
          scopeBar,
          if (_loadingDiffs)
            GrassBagCard(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 32),
              child: Center(child: GrassBagActivityIndicator(color: t.primary)),
            )
          else if (state.connectionPhase != ConnectionPhase.connected)
            GrassBagCard(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
              child: Column(
                children: [
                  Icon(CupertinoIcons.wifi_exclamationmark, size: 30, color: t.warn),
                  const SizedBox(height: 8),
                  Text(
                    '尚未连接到 DSH 主机',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text2),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    '连接在线主机后即可扫描当前工作区 Git 改动',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12, color: t.text3),
                  ),
                  const SizedBox(height: 12),
                  GrassBagSecondaryGlassButton(
                    label: '重试连接',
                    icon: CupertinoIcons.refresh,
                    tier: state.glassTier,
                    insideGlass: true,
                    height: 36,
                    onTap: () => ref.read(appProvider.notifier).probeAndRefreshHost(state.activeHostId),
                  ),
                ],
              ),
            )
          else
            GrassBagCard(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
              child: Column(
                children: [
                  Icon(CupertinoIcons.checkmark_seal, size: 30, color: t.text3),
                  const SizedBox(height: 8),
                  Text(
                    diffScope == 'staged'
                        ? '当前暂存区没有改动文件'
                        : (diffScope == 'unstaged' ? '当前工作树没有未暂存改动' : '当前工作区没有未提交的文件改动'),
                    style: TextStyle(fontSize: 13.5, color: t.text2),
                  ),
                  const SizedBox(height: 12),
                  GrassBagSecondaryGlassButton(
                    label: '重新扫描 Git 改动',
                    icon: CupertinoIcons.refresh,
                    tier: state.glassTier,
                    insideGlass: true,
                    height: 36,
                    onTap: () => unawaited(_refreshDiffs(diffScope)),
                  ),
                ],
              ),
            ),
        ],
      );
    }
    final totalAdded = state.workspaceDiffs.fold<int>(0, (sum, d) => sum + d.added);
    final totalRemoved = state.workspaceDiffs.fold<int>(0, (sum, d) => sum + d.removed);
    final autoFoldMany = state.workspaceDiffs.length > 3;
    bool isDiffCollapsed(int index, WorkspaceDiffRecord d) {
      if (_collapsedDiffPaths.contains(d.path)) return true;
      if (_manuallyExpandedDiffPaths.contains(d.path)) return false;
      return autoFoldMany && index >= 2;
    }

    final allCollapsed = state.workspaceDiffs.isNotEmpty &&
        List<int>.generate(state.workspaceDiffs.length, (i) => i)
            .every((i) => isDiffCollapsed(i, state.workspaceDiffs[i]));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!state.activeHost.directMode) ...[
          _buildGitToolbarAndCheckpointsHeader(context, state, t),
          _buildGitCommitWorkbenchCard(context, state, t),
        ],
        scopeBar,
        if (_loadingDiffs)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: GrassBagProgressBar(
              height: 3.5,
              color: t.primary,
              trackColor: t.fill1,
            ),
          ),
        // Aggregate Diff stats + expand/collapse all toggle
        Padding(
          padding: const EdgeInsets.only(left: 2, right: 2, bottom: 10),
          child: Row(
            children: [
              Text(
                '${state.workspaceDiffs.length} 个改动文件',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text3),
              ),
              const SizedBox(width: 8),
              GrassBagFresnelGlassSurface(
                isPill: true,
                innerWell: true,
                tintColor: t.okSoft,
                padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2),
                child: Text(
                  '+$totalAdded',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 10.8,
                    fontWeight: FontWeight.w700,
                    color: t.ok,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              GrassBagFresnelGlassSurface(
                isPill: true,
                innerWell: true,
                tintColor: t.errSoft,
                padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2),
                child: Text(
                  '-$totalRemoved',
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: 10.8,
                    fontWeight: FontWeight.w700,
                    color: t.err,
                  ),
                ),
              ),
              const Spacer(),
              if (state.workspaceDiffs.length > 1)
                GrassBagSpringTap(
                  pressedScale: 0.94,
                  haptic: true,
                  onTap: () {
                    setState(() {
                      if (allCollapsed) {
                        _collapsedDiffPaths.clear();
                        _manuallyExpandedDiffPaths
                            .addAll(state.workspaceDiffs.map((d) => d.path));
                      } else {
                        _manuallyExpandedDiffPaths.clear();
                        _collapsedDiffPaths.addAll(state.workspaceDiffs.map((d) => d.path));
                      }
                    });
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: Text(
                      allCollapsed ? '全部展开' : '全部收起',
                      style: TextStyle(fontSize: 11.8, fontWeight: FontWeight.w600, color: t.primary),
                    ),
                  ),
                ),
            ],
          ),
        ),
        for (var diffIdx = 0; diffIdx < state.workspaceDiffs.length; diffIdx++) ...[
          () {
            final diff = state.workspaceDiffs[diffIdx];
            final collapsed = isDiffCollapsed(diffIdx, diff);
            final statusColor = switch (diff.summary) {
              '新增' || '未跟踪' => t.ok,
              '已删除' => t.err,
              '重命名' => t.warn,
              _ => t.primary,
            };
            final statusSoft = switch (diff.summary) {
              '新增' || '未跟踪' => t.okSoft,
              '已删除' => t.errSoft,
              '重命名' => t.warnSoft,
              _ => t.primarySoft,
            };
            return RepaintBoundary(
              child: GrassBagCard(
                padding: const EdgeInsets.all(13),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        GrassBagSpringTap(
                          pressedScale: 0.88,
                          enablePointerGlow: false,
                          haptic: true,
                          onTap: () {
                            setState(() {
                              if (collapsed) {
                                _collapsedDiffPaths.remove(diff.path);
                                _manuallyExpandedDiffPaths.add(diff.path);
                              } else {
                                _manuallyExpandedDiffPaths.remove(diff.path);
                                _collapsedDiffPaths.add(diff.path);
                              }
                            });
                          },
                          child: SizedBox(
                            width: 34,
                            height: 36,
                            child: Center(
                              child: AnimatedRotation(
                                turns: collapsed ? 0.0 : 0.25,
                                duration: GrassBagMotion.duration(
                                  context,
                                  const Duration(milliseconds: 210),
                                ),
                                curve: Curves.easeOutCubic,
                                child: Icon(
                                  CupertinoIcons.chevron_right,
                                  size: 13.5,
                                  color: t.text3,
                                ),
                              ),
                            ),
                          ),
                        ),
                        Expanded(
                          child: GrassBagSpringTap(
                            pressedScale: 0.985,
                            haptic: true,
                            onTap: () => _openDiffRecordSheet(context, diff),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  () {
                                    final p = diff.path;
                                    if (p.length <= 36 || !p.contains('/')) return p;
                                    final segs = p.split('/').where((s) => s.isNotEmpty).toList();
                                    if (segs.length < 3) return p;
                                    return '${segs.first}/…/${segs[segs.length - 2]}/${segs.last}';
                                  }(),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: t.text,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Wrap(
                                  spacing: 5,
                                  runSpacing: 4,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    GrassBagFresnelGlassSurface(
                                      isPill: true,
                                      innerWell: true,
                                      tintColor: statusSoft,
                                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                      child: Text(
                                        diff.summary,
                                        style: TextStyle(
                                          fontSize: 10.2,
                                          fontWeight: FontWeight.w700,
                                          color: statusColor,
                                        ),
                                      ),
                                    ),
                                    if (diff.binary)
                                      GrassBagFresnelGlassSurface(
                                        isPill: true,
                                        innerWell: true,
                                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                                        child: Text(
                                          '二进制',
                                          style: TextStyle(
                                            fontSize: 10.2,
                                            fontWeight: FontWeight.w600,
                                            color: t.text3,
                                          ),
                                        ),
                                      ),
                                    if (diff.previousPath != null &&
                                        diff.previousPath != diff.path)
                                      Text(
                                        '原路径：${diff.previousPath}',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontFamily: 'monospace',
                                          fontSize: 10.5,
                                          color: t.text3,
                                        ),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            GrassBagFresnelGlassSurface(
                              isPill: true,
                              innerWell: true,
                              tintColor: t.okSoft,
                              padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2),
                              child: Text(
                                '+${diff.added}',
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: t.ok,
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            GrassBagFresnelGlassSurface(
                              isPill: true,
                              innerWell: true,
                              tintColor: t.errSoft,
                              padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2),
                              child: Text(
                                '-${diff.removed}',
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: t.err,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                    GrassBagSmoothDisclosure(
                      expanded: !collapsed,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const SizedBox(height: 9),
                          if (diff.binary || diff.unifiedDiff.trim().isEmpty)
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                              decoration: BoxDecoration(
                                color: t.fill1,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: t.sep, width: 0.6),
                              ),
                              child: Text(
                                diff.binary
                                    ? '二进制文件变更，不支持行级 Diff 预览'
                                    : (diff.oversized
                                        ? '补丁体积过大，点击下方全屏或打开完整文件查看'
                                        : '暂无详细文本补丁'),
                                style: TextStyle(fontSize: 11.8, color: t.text3),
                              ),
                            )
                          else
                            _UnifiedDiffCodeBox(diffText: diff.unifiedDiff, maxPreviewLines: 12),
                          const SizedBox(height: 8),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              if (!state.activeHost.directMode && _gitStatus['isRepo'] == true) ...[
                                () {
                                  final stagedList = (_gitStatus['stagedPaths'] as List?)
                                          ?.map((e) => e.toString())
                                          .toSet() ??
                                      const <String>{};
                                  final isStaged = diffScope == 'staged' || stagedList.contains(diff.path);
                                  final busy = _busyGitPaths.contains(diff.path);
                                  return Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      GrassBagSpringTap(
                                        enabled: !busy,
                                        pressedScale: 0.94,
                                        haptic: true,
                                        onTap: () => unawaited(_toggleFileStage(diff.path, unstage: isStaged)),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                                          child: Text(
                                            isStaged ? '取消暂存' : '暂存',
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600,
                                              color: isStaged ? t.warn : t.ok,
                                            ),
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      GrassBagSpringTap(
                                        enabled: !busy,
                                        pressedScale: 0.94,
                                        haptic: true,
                                        onTap: () => unawaited(_confirmDiscardDiff(context, diff)),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                                          child: Text(
                                            '丢弃',
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600,
                                              color: t.err,
                                            ),
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                    ],
                                  );
                                }(),
                              ],
                              if (!diff.binary && diff.unifiedDiff.trim().isNotEmpty) ...[
                                GrassBagSpringTap(
                                  pressedScale: 0.95,
                                  haptic: true,
                                  onTap: () {
                                    final rawLines = diff.unifiedDiff.trim().split('\n');
                                    final clipped = rawLines.length > 44
                                        ? '${rawLines.take(44).join('\n')}\n... (已截断)'
                                        : rawLines.join('\n');
                                    _quoteFromWorkbenchAndReturn(
                                      '```diff\n$clipped\n```',
                                      sourceLabel: diff.path,
                                    );
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Icon(CupertinoIcons.quote_bubble, size: 12, color: t.primary),
                                        const SizedBox(width: 3.5),
                                        Text(
                                          '引用补丁',
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: FontWeight.w600,
                                            color: t.primary,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                              ],
                              if (diff.summary != '已删除') ...[
                                GrassBagSpringTap(
                                  pressedScale: 0.95,
                                  haptic: true,
                                  onTap: () => showWorkspaceFilePreviewSheet(context, path: diff.path),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                                    child: Text(
                                      '完整文件',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: t.text2,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                              ],
                              GrassBagSpringTap(
                                pressedScale: 0.95,
                                haptic: true,
                                onTap: () => _openDiffRecordSheet(context, diff),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                                  child: Text(
                                    '全屏查看补丁 ›',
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
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          }(),
          const SizedBox(height: 12),
        ],
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 2: 终端 (PTY Launch + Active Background Jobs)
  // ---------------------------------------------------------------------------
  Widget _buildTerminalTab(
    BuildContext context,
    GrassBagAppState state,
    GrassBagController ctrl,
    GrassBagTokens t,
  ) {
    final rawCwd = state.isTemporaryChat
        ? (state.temporaryChatCwd?.trim().isNotEmpty == true
            ? state.temporaryChatCwd!.trim()
            : '临时沙箱')
        : (state.activeSession?.cwd ??
            state.activeWorkspaceItem?.path ??
            (state.activeWorkspaceDisplayName.isEmpty ? '~' : state.activeWorkspaceDisplayName));
    final displayCwd = rawCwd.replaceFirst(RegExp(r'^/(?:Users|home)/[^/]+/'), '~/');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (state.planMode) ...[
          GrassBagCard(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            child: Row(
              children: [
                GrassBagSquircleIcon(
                  icon: CupertinoIcons.list_bullet_indent,
                  color: t.dusk,
                  size: 32,
                  iconSize: 15,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '计划模式开启中',
                        style: TextStyle(
                          fontSize: 13.2,
                          fontWeight: FontWeight.w700,
                          color: t.dusk,
                        ),
                      ),
                      const SizedBox(height: 1.5),
                      Text(
                        '当前仅输出执行方案不直接改文件，可在输入框上方审阅勾选步骤并执行',
                        style: TextStyle(fontSize: 11.5, color: t.text3),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                GrassBagSpringTap(
                  haptic: true,
                  onTap: () => unawaited(ctrl.setPlanMode(false)),
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    interactive: true,
                    tintColor: t.duskSoft,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                    child: Text(
                      '退出计划',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: t.dusk,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        if (widget.isTabletPane) ...[
          SizedBox(
            height: 410,
            child: ClipRSuperellipse(
              borderRadius: BorderRadius.circular(18),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  border: Border.all(color: t.sep, width: 0.7),
                ),
                child: const TerminalPage(embedded: true),
              ),
            ),
          ),
          const SizedBox(height: 12),
        ],
        GrassBagCard(
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  GrassBagSquircleIcon(
                    icon: CupertinoIcons.chevron_left_slash_chevron_right,
                    color: t.primary,
                    size: 36,
                    iconSize: 17,
                  ),
                  const SizedBox(width: 11),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '交互式多标签终端',
                          style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: t.text),
                        ),
                        Text(
                          '工作目录：$displayCwd',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, fontFamily: 'monospace', color: t.text3),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: GrassBagPrimaryGlassButton(
                      label: '进入全屏终端',
                      icon: CupertinoIcons.play_fill,
                      tier: state.glassTier,
                      insideGlass: true,
                      onTap: widget.onOpenTerminal,
                    ),
                  ),
                  if (!state.activeHost.directMode) ...[
                    const SizedBox(width: 8),
                    Expanded(
                      child: GrassBagSecondaryGlassButton(
                        label: 'Web 端口预览',
                        icon: CupertinoIcons.globe,
                        tier: state.glassTier,
                        insideGlass: true,
                        accentForeground: true,
                        onTap: () => showLivePortPreviewSheet(context),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Padding(
          padding: const EdgeInsets.only(left: 4, right: 4, bottom: 6),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '活跃 DSH 终端 (${_liveTerminals.length})',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text3),
                ),
              ),
              GrassBagSpringTap(
                enabled: !_loadingTerminals,
                enablePointerGlow: false,
                haptic: true,
                onTap: () => unawaited(_refreshTerminals()),
                child: GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  interactive: !_loadingTerminals,
                  tintColor: t.primarySoft,
                  padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 6),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_loadingTerminals)
                        GrassBagActivityIndicator(radius: 6.5, color: t.primary)
                      else
                        Icon(CupertinoIcons.refresh, size: 12.5, color: t.primary),
                      const SizedBox(width: 4),
                      Text(
                        '刷新',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        GrassBagGroupedSection(
          children: _liveTerminals.isEmpty
              ? [
                  GrassBagListTile(
                    leading: GrassBagSquircleIcon(
                      icon: CupertinoIcons.chevron_left_slash_chevron_right,
                      color: t.text3,
                      size: 32,
                      iconSize: 15,
                    ),
                    title: const Text('暂无活跃的终端会话'),
                    subtitle: const Text('点此或上方「进入全屏终端」立即新建会话'),
                    showChevron: true,
                    onTap: widget.onOpenTerminal,
                  ),
                ]
              : [
                  for (final term in _liveTerminals)
                    () {
                      final termId = (term['terminalId'] ?? term['id'] ?? '').toString();
                      final title = (term['title'] ?? term['command'] ?? term['shell'] ?? termId).toString();
                      final cwd = (term['cwd'] ?? '').toString();
                      final status = (term['status'] ?? (term['alive'] == false ? 'exited' : 'running')).toString();
                      final statusZh = status == 'exited' ? '已结束' : '运行中';
                      return GrassBagListTile(
                        leading: GrassBagSquircleIcon(
                          icon: CupertinoIcons.chevron_left_slash_chevron_right,
                          color: status == 'exited' ? t.text3 : t.ok,
                          size: 32,
                          iconSize: 15,
                        ),
                        title: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
                        ),
                        subtitle: Text(cwd.isNotEmpty ? '$cwd · $statusZh' : '$termId · $statusZh'),
                        onTap: () {
                          if (status == 'exited') {
                            ref.read(appProvider.notifier).showToast(
                                  '该远程终端已结束，正在打开新终端',
                                  tone: ToastTone.info,
                                );
                            widget.onOpenTerminal();
                            return;
                          }
                          if (termId.isNotEmpty) {
                            Navigator.of(context).push(
                              GrassBagPageRoute<void>(
                                builder: (_) => TerminalPage(
                                  initialTerminalId: termId,
                                  initialSessionId: state.activeSessionId,
                                  initialTitle: title,
                                ),
                              ),
                            );
                          } else {
                            widget.onOpenTerminal();
                          }
                        },
                        trailing: (termId.isNotEmpty && status != 'exited')
                            ? GrassBagSpringTap(
                                enablePointerGlow: false,
                                haptic: true,
                                onTap: () async {
                                  final ok = await showGrassBagConfirmDialog(
                                    context,
                                    title: '关闭远程终端？',
                                    message: '将终止终端「$title」的 PTY 会话，正在运行的进程可能会退出。',
                                    confirmLabel: '关闭终端',
                                    isDestructive: true,
                                  );
                                  if (ok && mounted) unawaited(_closeRemoteTerminal(termId));
                                },
                                child: GrassBagFresnelGlassSurface(
                                  isPill: true,
                                  innerWell: true,
                                  interactive: true,
                                  tintColor: t.errSoft,
                                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7.5),
                                  child: Text(
                                    '关闭',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: t.err,
                                    ),
                                  ),
                                ),
                              )
                            : null,
                      );
                    }(),
                ],
        ),
        const SizedBox(height: 14),
        GrassBagGroupedSection(
          header: '关联后台任务 (${state.jobs.length})',
          children: [
            for (final j in state.jobs.take(3))
              () {
                final st = j.status.toLowerCase();
                final isRunning = st == 'running';
                final isFailed = st == 'failed' || st == 'error' || st.contains('fail');
                final isKilled = st == 'killed' || st == 'cancelled' || st == 'canceled';
                final statusLabel = isFailed ? '失败' : (isKilled ? '已终止' : '完成');
                final statusColor = isFailed ? t.err : (isKilled ? t.warn : t.text3);
                return GrassBagListTile(
                  leading: GrassBagSquircleIcon(
                    icon: isRunning
                        ? CupertinoIcons.waveform_path_ecg
                        : (isFailed
                            ? CupertinoIcons.exclamationmark_triangle_fill
                            : (isKilled
                                ? CupertinoIcons.stop_circle
                                : CupertinoIcons.checkmark_alt)),
                    color: isRunning ? t.ok : statusColor,
                    size: 32,
                    iconSize: 15,
                  ),
                  title: Text(
                    j.command,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
                  ),
                  subtitle: Text('${j.cwd} · ${j.startedAtLabel}'),
                  onTap: () => Navigator.of(context).push(
                    GrassBagPageRoute<void>(builder: (_) => const JobsPage()),
                  ),
                  trailing: isRunning
                      ? GrassBagSpringTap(
                          enablePointerGlow: false,
                          haptic: true,
                          onTap: () async {
                            final ok = await showGrassBagConfirmDialog(
                              context,
                              title: '终止后台任务？',
                              message: '确定强制终止正在运行的「${j.command}」吗？',
                              confirmLabel: '确认终止',
                              isDestructive: true,
                            );
                            if (ok) ctrl.killJob(j.id);
                          },
                          child: GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            interactive: true,
                            tintColor: t.errSoft,
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7.5),
                            child: Text(
                              '终止',
                              style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.err),
                            ),
                          ),
                        )
                      : Text(
                          statusLabel,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: isFailed ? FontWeight.w600 : FontWeight.w400,
                            color: statusColor,
                          ),
                        ),
                );
              }(),
            GrassBagListTile(
              title: Text('管理全部后台任务', style: TextStyle(color: t.primary, fontWeight: FontWeight.w600)),
              showChevron: true,
              onTap: () => Navigator.of(context).push(
                GrassBagPageRoute<void>(builder: (_) => const JobsPage()),
              ),
            ),
          ],
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 3: 进度 (Interactive Todos + Long-Term Autonomous Goals CRUD)
  // ---------------------------------------------------------------------------
  Widget _buildProgressTab(
    BuildContext context,
    GrassBagAppState state,
    GrassBagController ctrl,
    GrassBagTokens t,
  ) {
    final doneCount = state.todos.where((e) => e.done).length;
    final ratio = state.todos.isEmpty ? 0.0 : doneCount / state.todos.length;
    final isLiveAgentSynced = state.connectionPhase == ConnectionPhase.connected;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (state.planMode) ...[
          GrassBagCard(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            child: Row(
              children: [
                GrassBagSquircleIcon(
                  icon: CupertinoIcons.list_bullet_indent,
                  color: t.dusk,
                  size: 32,
                  iconSize: 15,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '计划模式开启中',
                        style: TextStyle(
                          fontSize: 13.2,
                          fontWeight: FontWeight.w700,
                          color: t.dusk,
                        ),
                      ),
                      const SizedBox(height: 1.5),
                      Text(
                        '当前仅输出执行方案不直接改文件，可在输入框上方审阅勾选步骤并执行',
                        style: TextStyle(fontSize: 11.5, color: t.text3),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                GrassBagSpringTap(
                  haptic: true,
                  onTap: () => unawaited(ctrl.setPlanMode(false)),
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    interactive: true,
                    tintColor: t.duskSoft,
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                    child: Text(
                      '退出计划',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: t.dusk,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        GrassBagCard(
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text('当前任务清单', style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                  if (isLiveAgentSynced) ...[
                    const SizedBox(width: 7),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: t.okSoft,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        'Agent 实时同步',
                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: t.ok),
                      ),
                    ),
                  ],
                  const Spacer(),
                  Text(
                    '$doneCount / ${state.todos.length}',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.primary),
                  ),
                ],
              ),
              const SizedBox(height: 9),
              GrassBagProgressBar(
                value: ratio,
                height: 6,
                trackColor: t.fill2,
                color: t.primary,
              ),
              const SizedBox(height: 10),
              if (state.todos.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    isLiveAgentSynced
                        ? '助手在执行多步骤任务时会自动同步拆解步骤到此处。'
                        : '暂无待办项，可在下方手动添加或等待助手在执行中自动拆解步骤。',
                    style: TextStyle(fontSize: 12.5, height: 1.4, color: t.text3),
                  ),
                ),
              for (final item in state.todos)
                () {
                  final rowInner = Row(
                    children: [
                      if (item.active && !item.done)
                        SizedBox(
                          width: 18,
                          height: 18,
                          child: Center(
                            child: GrassBagActivityIndicator(radius: 7, color: t.primary),
                          ),
                        )
                      else
                        Icon(
                          item.done
                              ? CupertinoIcons.checkmark_circle_fill
                              : CupertinoIcons.circle,
                          size: 18,
                          color: item.done ? t.ok : t.text3,
                        ),
                        const SizedBox(width: 9),
                        Expanded(
                          child: Text(
                            item.title,
                            style: TextStyle(
                              fontSize: 13.5,
                              decoration: item.done ? TextDecoration.lineThrough : null,
                              color: item.done
                                  ? t.text3
                                  : (item.active ? t.primary : t.text),
                              fontWeight: item.active
                                  ? FontWeight.w600
                                  : (item.done ? FontWeight.w400 : FontWeight.w500),
                            ),
                          ),
                        ),
                        if (item.active && !item.done) ...[
                          const SizedBox(width: 6),
                          GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            tintColor: t.primary.withValues(alpha: t.isDark ? 0.28 : 0.14),
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                            child: Text(
                              '进行中',
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                                color: t.primary,
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(width: 4),
                        Tooltip(
                          message: '引用此步骤到对话追问',
                          child: GrassBagSpringTap(
                            pressedScale: 0.88,
                            enablePointerGlow: false,
                            haptic: true,
                            minHitWidth: 34,
                            minHitHeight: 34,
                            onTap: () => _quoteFromWorkbenchAndReturn(
                              item.title,
                              sourceLabel: item.done ? '已完成步骤' : '待办步骤',
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(6),
                              child: Icon(
                                CupertinoIcons.quote_bubble,
                                size: 13.5,
                                color: t.text3,
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  final Widget rowBody = Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: item.active
                        ? GrassBagFresnelGlassSurface(
                            borderRadius: 13,
                            innerWell: true,
                            tintColor: t.primarySoft,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                            child: rowInner,
                          )
                        : Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 4),
                            child: rowInner,
                          ),
                  );
                  if (isLiveAgentSynced) {
                    return GrassBagSpringTap(
                      haptic: true,
                      onTap: () {
                        Clipboard.setData(ClipboardData(text: item.title));
                        ctrl.showToast('已复制步骤内容（点右侧引号可引用追问）', tone: ToastTone.ok);
                      },
                      child: rowBody,
                    );
                  }
                  return GrassBagSpringTap(
                    onTap: () => ctrl.toggleTodo(item.id),
                    haptic: true,
                    child: rowBody,
                  );
                }(),
              if (!isLiveAgentSynced) ...[
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: GrassBagTextField(
                        controller: _todoCtrl,
                        insideGlass: true,
                        placeholder: '添加新待办项…',
                        fontSize: 13,
                        borderRadius: 12,
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                        onSubmitted: (v) {
                          ctrl.addTodo(v);
                          _todoCtrl.clear();
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    GrassBagPrimaryGlassButton(
                      label: '添加',
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 15),
                      tier: state.glassTier,
                      insideGlass: true,
                      onTap: () {
                        ctrl.addTodo(_todoCtrl.text);
                        _todoCtrl.clear();
                      },
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 14),

        // Long-term autonomous Goals section (DSH allows 1 active goal per session)
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Padding(
              padding: const EdgeInsets.only(left: 8),
              child: Text(
                '长期自主目标 (/goal)',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text3),
              ),
            ),
            if (!state.goals.any((g) => !g.isCompleted))
              GrassBagSpringTap(
                onTap: () => _openAddGoalSheet(context, state.chatScope),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                  child: Text(
                    '+ 新建目标',
                    style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.primary),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        if (state.goals.isEmpty)
          GrassBagCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 22),
            child: Column(
              children: [
                Icon(CupertinoIcons.flag, size: 26, color: t.text3),
                const SizedBox(height: 8),
                Text(
                  '尚未设定长期自主目标',
                  style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text2),
                ),
                const SizedBox(height: 4),
                Text(
                  '设定阶段验收标准后，助手会在长任务中持续核对目标达成情况',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, color: t.text3),
                ),
                const SizedBox(height: 12),
                GrassBagSecondaryGlassButton(
                  label: '新建目标',
                  icon: CupertinoIcons.add,
                  height: 36,
                  tier: state.glassTier,
                  insideGlass: true,
                  accentForeground: true,
                  onTap: () => _openAddGoalSheet(context, state.chatScope),
                ),
              ],
            ),
          ),
        for (final g in state.goals) ...[
          GrassBagCard(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        g.title,
                        style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.text),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 2.5),
                      decoration: BoxDecoration(
                        color: g.isCompleted
                            ? t.okSoft
                            : (g.isBlocked
                                ? t.errSoft
                                : (g.isPaused || g.isDisarmed ? t.warnSoft : t.primarySoft)),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        g.statusLabel,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: g.isCompleted
                              ? t.ok
                              : (g.isBlocked
                                  ? t.err
                                  : (g.isPaused || g.isDisarmed ? t.warn : t.primary)),
                        ),
                      ),
                    ),
                  ],
                ),
                if (g.criteria.isNotEmpty) ...[
                  const SizedBox(height: 5),
                  Text(g.criteria, style: TextStyle(fontSize: 12, height: 1.4, color: t.text2)),
                ],
                if (g.isBlocked && (g.blockedReasonMessage?.isNotEmpty == true || g.blockedReasonCode?.isNotEmpty == true)) ...[
                  const SizedBox(height: 8),
                  GrassBagStatusBanner(
                    tone: GrassBagBannerTone.warn,
                    borderRadius: 12,
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    message: g.blockedReasonMessage?.isNotEmpty == true
                        ? g.blockedReasonMessage!
                        : '目标已阻塞（${g.blockedReasonCode}），需人工确认或调整后恢复。',
                  ),
                ] else if (g.isDisarmed) ...[
                  const SizedBox(height: 7),
                  Text(
                    '会话重载后默认处于待恢复状态，点击「恢复执行」继续自动推进。',
                    style: TextStyle(fontSize: 11.5, color: t.warn),
                  ),
                ],
                const SizedBox(height: 9),
                GrassBagProgressBar(
                  value: g.isCompleted
                      ? 1.0
                      : (g.progressPct > 0
                          ? g.progressPct / 100.0
                          : (g.isArmed ? null : 0.0)),
                  height: 5,
                  trackColor: t.fill2,
                  color: g.isCompleted
                      ? t.ok
                      : (g.isBlocked ? t.err : (g.isPaused || g.isDisarmed ? t.warn : t.primary)),
                ),
                const SizedBox(height: 9),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (!g.isCompleted) ...[
                            if (!g.isDraft &&
                                (state.isTemporaryChat || !g.isActivationUnknown || state.canReadGoalActivation))
                              GrassBagSpringTap(
                                onTap: () {
                                  final status = g.isArmed ? 'paused' : 'active';
                                  if (state.isTemporaryChat) {
                                    ctrl.updateGoalStatus(g.id, status);
                                  } else if (g.isActivationUnknown) {
                                    ctrl.refreshGoalActivation(state.chatScope, g);
                                  } else {
                                    ctrl.updateOrdinaryGoalStatus(g, status, owner: state.chatScope);
                                  }
                                },
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                                  child: Text(
                                    !state.isTemporaryChat && g.isActivationUnknown
                                        ? '刷新目标状态'
                                        : (g.isArmed ? '暂停' : '恢复执行'),
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      color: g.isArmed ? t.text2 : t.primary,
                                    ),
                                  ),
                                ),
                              ),
                            GrassBagSpringTap(
                              onTap: () => _openAddGoalSheet(context, state.chatScope, existing: g),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                                child: Text(
                                  '编辑',
                                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.text2),
                                ),
                              ),
                            ),
                            if (!g.isDraft) GrassBagSpringTap(
                              onTap: () {
                                if (state.isTemporaryChat) {
                                  ctrl.updateGoalStatus(g.id, 'completed');
                                } else {
                                  ctrl.updateOrdinaryGoalStatus(g, 'completed', owner: state.chatScope);
                                }
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                                child: Text(
                                  '标记达成',
                                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: t.ok),
                                ),
                              ),
                            ),
                            if (g.isBlocked || g.isPaused || g.isDisarmed)
                              GrassBagSpringTap(
                                haptic: true,
                                onTap: () => _quoteFromWorkbenchAndReturn(
                                  '目标「${g.title}」（状态：${g.statusLabel}）${g.blockedReasonMessage?.isNotEmpty == true ? '：${g.blockedReasonMessage}' : ''}',
                                  sourceLabel: '长期目标',
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                                  child: Text(
                                    '引用到对话',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      color: t.primary,
                                    ),
                                  ),
                                ),
                              ),
                          ] else
                            Text(
                              '已完成目标',
                              style: TextStyle(fontSize: 11.5, color: t.ok),
                            ),
                        ],
                      ),
                    ),
                    GrassBagSpringTap(
                      onTap: () async {
                        final ok = await showGrassBagConfirmDialog(
                          context,
                          title: '清除目标「${g.title}」？',
                          message: '清除后该长期目标将被移除。',
                          confirmLabel: '清除',
                          isDestructive: true,
                        );
                        if (!ok || !mounted) return;
                        if (!_goalStillSelected(ref.read(appProvider), state.chatScope, g)) {
                          ctrl.showToast(_goalChangedMessage, tone: ToastTone.warn);
                          return;
                        }
                        await ctrl.deleteGoal(g.id);
                      },
                      child: SizedBox(
                        width: 34,
                        height: 34,
                        child: Center(child: Icon(CupertinoIcons.trash, size: 15, color: t.text3)),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
        ],
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 4: 轨迹 (Full Token / Speed / Cache Telemetry + Context + Step Timeline)
  // ---------------------------------------------------------------------------
  Widget _buildTimelineTab(
    BuildContext context,
    GrassBagAppState state,
    GrassBagController ctrl,
    GrassBagTokens t,
  ) {
    final host = state.activeHost;
    final tel = state.sessionTelemetry;
    final steps = <NormalizedStep>[for (final turn in state.turns) ...turn.steps];
    final turnsWithUsage = [
      for (int i = 0; i < state.turns.length; i++)
        if (state.turns[i].usage != null) (i + 1, state.turns[i]),
    ];
    final tps = tel.effectiveTps;
    final avgTtft = tel.avgTtftMs;
    final hitRate = tel.cacheHitRate;
    final totalActiveMs = tel.totalActiveMs;
    final llmShare = totalActiveMs > 0 ? (tel.llmMs / totalActiveMs).clamp(0.0, 1.0) : 0.0;
    final ctxColor = state.contextPct >= 85
        ? t.err
        : (state.contextPct >= 65 ? t.warn : t.ok);
    final ctxStatusText = state.contextPct >= 85
        ? '接近上限'
        : (state.contextPct >= 65 ? '注意占用' : '状态充裕');
    final visibleSteps = _showAllTimelineSteps || steps.length <= 12
        ? steps
        : steps.sublist(steps.length - 12);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Speed, TTFT & Latency Distribution Card
        GrassBagCard(
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(CupertinoIcons.speedometer, size: 15.5, color: t.primary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '生成速度与耗时',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (state.isStreaming && tel.liveTps != null)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(
                        color: t.okSoft,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '实时 ${tel.liveTps!.toStringAsFixed(1)} tok/s',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: t.ok,
                        ),
                      ),
                    )
                  else if (tel.stepsCount > 0)
                    Text(
                      '${tel.turnsCount} 轮 · ${tel.stepsCount} 步',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: t.text3,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 11),
              Row(
                children: [
                  Expanded(
                    child: _MetricTile(
                      value: tps != null ? '${tps.toStringAsFixed(tps >= 100 ? 0 : 1)} t/s' : '--',
                      label: state.isStreaming && tel.liveTps != null ? '实时速率' : '平均解码速度',
                      accentColor: tps != null ? t.primary : null,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: _MetricTile(
                      value: avgTtft != null ? formatDurationMs(avgTtft) : '--',
                      label: '平均首字 (TTFT)',
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: _MetricTile(
                      value: tel.decodeMs > 0 ? formatDurationMs(tel.decodeMs) : '--',
                      label: '纯解码耗时',
                    ),
                  ),
                ],
              ),
              if (totalActiveMs > 0) ...[
                const SizedBox(height: 11),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: SizedBox(
                    height: 7,
                    child: Row(
                      children: [
                        if (llmShare > 0)
                          Expanded(
                            flex: (llmShare * 1000).round().clamp(1, 1000),
                            child: Container(color: t.primary),
                          ),
                        if (1.0 - llmShare > 0.001)
                          Expanded(
                            flex: ((1.0 - llmShare) * 1000).round().clamp(1, 1000),
                            child: Container(color: t.ok),
                          ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                _TelemetryKvRow(
                  dotColor: t.primary,
                  label: 'LLM 推理总耗时（含首字等待）',
                  value: formatDurationMs(tel.llmMs),
                  subValue: '${(llmShare * 100).toStringAsFixed(0)}%',
                ),
                _TelemetryKvRow(
                  dotColor: t.ok,
                  label: '工具执行总耗时',
                  value: formatDurationMs(tel.toolMs),
                  subValue: '${((1 - llmShare) * 100).toStringAsFixed(0)}%',
                ),
                if (tel.decodeTokens > 0)
                  _TelemetryKvRow(
                    label: '累计解码输出',
                    value: '${formatCompactTokens(tel.decodeTokens)} tok',
                    subValue: formatExactInt(tel.decodeTokens),
                  ),
                if (tel.subagentSettledMs > 0)
                  _TelemetryKvRow(
                    label: '子代理累计耗时',
                    value: formatDurationMs(tel.subagentSettledMs),
                  ),
              ] else ...[
                const SizedBox(height: 8),
                Text(
                  '发送对话后将实时采集首字延迟 (TTFT)、解码速率 (tok/s) 与工具耗时。',
                  style: TextStyle(fontSize: 11.5, color: t.text3),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),

        // 2. Token & Prompt Cache Detail Card
        GrassBagCard(
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(CupertinoIcons.bolt_fill, size: 15, color: t.ok),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Token 与 Prompt 缓存',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                    decoration: BoxDecoration(
                      color: hitRate != null && hitRate >= 0.5 ? t.okSoft : t.fill1,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      hitRate != null
                          ? '命中率 ${(hitRate * 100).toStringAsFixed(1)}%'
                          : '暂无缓存数据',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: hitRate != null && hitRate >= 0.5 ? t.ok : t.text3,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '缓存命中越高，回复越快、Token 消耗越低',
                style: TextStyle(fontSize: 11, color: t.text3),
              ),
              if (tel.totalInputTokens > 0) ...[
                const SizedBox(height: 10),
                ClipRRect(
                  borderRadius: BorderRadius.circular(999),
                  child: SizedBox(
                    height: 8,
                    child: Row(
                      children: [
                        if (tel.cacheReadTokens > 0)
                          Expanded(
                            flex: tel.cacheReadTokens.clamp(1, 1000000000),
                            child: Container(color: t.ok),
                          ),
                        if (tel.cacheWriteTokens > 0)
                          Expanded(
                            flex: tel.cacheWriteTokens.clamp(1, 1000000000),
                            child: Container(color: t.warn),
                          ),
                        if (tel.uncachedInputTokens > 0)
                          Expanded(
                            flex: tel.uncachedInputTokens.clamp(1, 1000000000),
                            child: Container(color: t.primary),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 10),
              _TelemetryKvRow(
                dotColor: t.ok,
                label: '缓存命中读取 (Cache Read)',
                value: formatCompactTokens(tel.cacheReadTokens),
                subValue: formatExactInt(tel.cacheReadTokens),
              ),
              _TelemetryKvRow(
                dotColor: t.warn,
                label: '缓存新建写入 (Cache Write)',
                value: formatCompactTokens(tel.cacheWriteTokens),
                subValue: formatExactInt(tel.cacheWriteTokens),
              ),
              _TelemetryKvRow(
                dotColor: t.primary,
                label: '未命中新输入 (Uncached In)',
                value: formatCompactTokens(tel.uncachedInputTokens),
                subValue: formatExactInt(tel.uncachedInputTokens),
              ),
              _TelemetryKvRow(
                dotColor: t.dusk,
                label: '模型生成输出 (Output)',
                value: formatCompactTokens(tel.outputTokens),
                subValue: formatExactInt(tel.outputTokens),
              ),
              Divider(height: 14, color: t.sep),
              _TelemetryKvRow(
                label: '会话累计总 Token',
                value: formatCompactTokens(tel.totalTokens),
                subValue: formatExactInt(tel.totalTokens),
                emphasize: true,
              ),
              ...() {
                final est = _estimateSessionPricing(state, tel);
                if (est == null) return const <Widget>[];
                final usd = est.costUsd;
                final cny = usd * 7.25;
                final savedUsd = est.cacheSavedUsd;
                return <Widget>[
                  _TelemetryKvRow(
                    dotColor: t.primary,
                    label: '真实模型费率估算 (models.dev)',
                    value: '\$${usd.toStringAsFixed(usd < 0.01 ? 4 : 3)}',
                    subValue: '≈ ¥${cny.toStringAsFixed(cny < 0.1 ? 3 : 2)}',
                    emphasize: true,
                  ),
                  if (savedUsd > 0.0001)
                    _TelemetryKvRow(
                      dotColor: t.ok,
                      label: 'Prompt 缓存已为你节省',
                      value: '\$${savedUsd.toStringAsFixed(savedUsd < 0.01 ? 4 : 3)}',
                      subValue: '≈ ¥${(savedUsd * 7.25).toStringAsFixed(2)}',
                    ),
                ];
              }(),
              if (tel.summaryInputTokens + tel.summaryOutputTokens + tel.summaryCacheReadTokens > 0)
                _TelemetryKvRow(
                  label: '压缩摘要消耗',
                  value: formatCompactTokens(
                    tel.summaryInputTokens + tel.summaryOutputTokens + tel.summaryCacheReadTokens,
                  ),
                  subValue: '输出 ${formatCompactTokens(tel.summaryOutputTokens)}',
                ),
              if (tel.modelGroups.isNotEmpty) ...[
                Divider(height: 16, color: t.sep),
                Text(
                  '按模型分组消耗 (${tel.modelGroups.length})',
                  style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.text3),
                ),
                const SizedBox(height: 7),
                for (final g in tel.modelGroups) ...[
                  Padding(
                    padding: const EdgeInsets.only(bottom: 7),
                    child: GrassBagFresnelGlassSurface(
                      borderRadius: 13,
                      innerWell: true,
                      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  g.provider.isNotEmpty ? '${g.provider} / ${g.model}' : g.model,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: t.text,
                                  ),
                                ),
                              ),
                              if (g.cacheHitRate != null)
                                GrassBagFresnelGlassSurface(
                                  isPill: true,
                                  innerWell: true,
                                  tintColor: t.okSoft,
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1.5),
                                  child: Text(
                                    '缓存 ${(g.cacheHitRate! * 100).toStringAsFixed(1)}%',
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w600,
                                      color: t.ok,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '输入 ${formatCompactTokens(g.uncachedInputTokens)} · '
                            '缓存读 ${formatCompactTokens(g.cacheReadTokens)}'
                            '${g.cacheWriteTokens > 0 ? ' · 缓存写 ${formatCompactTokens(g.cacheWriteTokens)}' : ''}'
                            ' · 输出 ${formatCompactTokens(g.outputTokens)}'
                            '${g.contextTokens > 0 ? ' · 窗口 ${formatCompactTokens(g.contextTokens)}' : ''}',
                            style: TextStyle(
                              fontSize: 11,
                              fontFeatures: const [FontFeature.tabularFigures()],
                              color: t.text2,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
        const SizedBox(height: 12),

        // 3. Context Window Composition & Pressure Card
        GrassBagCard(
          padding: const EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(CupertinoIcons.chart_pie_fill, size: 15, color: t.primary),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '上下文窗口构成',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontWeight: FontWeight.w600, color: t.text),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2),
                    decoration: BoxDecoration(
                      color: ctxColor.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '$ctxStatusText · ${state.contextPct}%',
                      style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: ctxColor),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                tel.pressureTokens > 0
                    ? '当前压力 ${formatCompactTokens(tel.pressureTokens)} / ${formatCompactTokens(tel.contextWindow > 0 ? tel.contextWindow : state.contextMaxK * 1000)}'
                        '${tel.projectedTokens > 0 ? ' · 下轮预估 ${formatCompactTokens(tel.projectedTokens)}' : ''}'
                    : '已用 ${state.contextUsedK}k / ${state.contextMaxK}k tokens',
                style: TextStyle(
                  fontSize: 11.5,
                  fontFeatures: const [FontFeature.tabularFigures()],
                  color: t.text2,
                ),
              ),
              const SizedBox(height: 9),
              _StackedContextBar(
                telemetry: tel,
                contextPct: state.contextPct,
                height: 9,
              ),
              const SizedBox(height: 10),
              if (tel.systemTokens + tel.toolsTokens + tel.messageTokens > 0) ...[
                _TelemetryKvRow(
                  dotColor: t.dusk,
                  label: '系统提示词 (System)',
                  value: formatCompactTokens(tel.systemTokens),
                  subValue: formatExactInt(tel.systemTokens),
                ),
                _TelemetryKvRow(
                  dotColor: t.ok,
                  label: '工具与 Schema 定义 (Tools)',
                  value: formatCompactTokens(tel.toolsTokens),
                  subValue: formatExactInt(tel.toolsTokens),
                ),
                _TelemetryKvRow(
                  dotColor: t.primary,
                  label: '历史对话消息 (Messages)',
                  value: formatCompactTokens(tel.messageTokens),
                  subValue: formatExactInt(tel.messageTokens),
                ),
                if (tel.otherContextTokens > 0)
                  _TelemetryKvRow(
                    dotColor: t.text3,
                    label: '附件 / 缓冲与开销',
                    value: formatCompactTokens(tel.otherContextTokens),
                    subValue: formatExactInt(tel.otherContextTokens),
                  ),
                if (tel.contextWindow > 0)
                  _TelemetryKvRow(
                    label: '剩余可用空间',
                    value: formatCompactTokens(tel.remainingContextTokens),
                    subValue: '${(100 - state.contextPct).clamp(0, 100)}%',
                  ),
              ],
              const SizedBox(height: 11),
              GrassBagPrimaryGlassButton(
                label: _compacting
                    ? '正在精简上下文…'
                    : (state.turns.isEmpty ? '暂无历史消息可精简' : '一键精简上下文 (/compact)'),
                icon: _compacting ? CupertinoIcons.hourglass : CupertinoIcons.wand_stars,
                height: 40,
                tier: state.glassTier,
                insideGlass: true,
                enabled: !_compacting && state.turns.isNotEmpty,
                onTap: (_compacting || state.turns.isEmpty)
                    ? null
                    : () async {
                        setState(() => _compacting = true);
                        try {
                          await ctrl.compactContext();
                        } finally {
                          if (mounted) setState(() => _compacting = false);
                        }
                      },
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),

        // 4. Per-Turn Token & Cache Breakdown
        if (turnsWithUsage.isNotEmpty) ...[
          GrassBagGroupedSection(
            header: '各轮次用量明细 (${turnsWithUsage.length} 轮)',
            children: [
              for (final item in (_showAllTurnsUsage
                  ? turnsWithUsage.reversed
                  : turnsWithUsage.reversed.take(8)))
                Builder(
                  builder: (_) {
                    final turnIdx = item.$1;
                    final turn = item.$2;
                    final u = turn.usage!;
                    final cr = u.cacheReadTokens ?? 0;
                    final cw = u.cacheWriteTokens ?? 0;
                    final totalIn = u.inputTokens + cr + cw;
                    final turnHit = totalIn > 0 ? ((cr / totalIn) * 100).toStringAsFixed(0) : null;
                    final promptPreview = turn.userMessage?.text.trim().isNotEmpty == true
                        ? turn.userMessage!.text.trim().split('\n').first
                        : '第 $turnIdx 轮回复';
                    return GrassBagListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                      onTap: widget.onJumpToTurn == null
                          ? null
                          : () {
                              final targetId = turn.turnId;
                              if (!widget.isTabletPane && Navigator.of(context).canPop()) {
                                Navigator.of(context).pop();
                              }
                              WidgetsBinding.instance.addPostFrameCallback((_) {
                                widget.onJumpToTurn?.call(targetId);
                              });
                            },
                      leading: Container(
                        constraints: const BoxConstraints(minWidth: 28, minHeight: 24),
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: t.fill1,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '#$turnIdx',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: t.text2,
                          ),
                        ),
                      ),
                      title: Text(
                        promptPreview,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: t.text),
                      ),
                      subtitle: Text(
                        '输入 ${formatCompactTokens(u.inputTokens)} · '
                        '输出 ${formatCompactTokens(u.outputTokens)}'
                        '${cr > 0 ? ' · 缓存读 ${formatCompactTokens(cr)}' : ''}'
                        '${cw > 0 ? ' · 缓存写 ${formatCompactTokens(cw)}' : ''}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: t.text3,
                        ),
                      ),
                      trailing: turnHit != null
                          ? Container(
                              padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2),
                              decoration: BoxDecoration(
                                color: cr > 0 ? t.okSoft : t.fill1,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                '$turnHit%',
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w600,
                                  color: cr > 0 ? t.ok : t.text3,
                                ),
                              ),
                            )
                          : null,
                    );
                  },
                ),
              if (turnsWithUsage.length > 8)
                GrassBagListTile(
                  title: Text(
                    _showAllTurnsUsage ? '仅显示最近 8 轮' : '展开全部 ${turnsWithUsage.length} 轮',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.primary),
                  ),
                  trailing: Icon(
                    _showAllTurnsUsage ? CupertinoIcons.chevron_up : CupertinoIcons.chevron_down,
                    size: 14,
                    color: t.primary,
                  ),
                  onTap: () => setState(() => _showAllTurnsUsage = !_showAllTurnsUsage),
                ),
            ],
          ),
          const SizedBox(height: 12),
        ],

        // 5. Execution Steps Timeline (capped for huge 200+ step sessions with 1-tap expand)
        if (steps.isNotEmpty) ...[
          GrassBagGroupedSection(
            header: '本对话执行轨迹 (${steps.length} 步)',
            children: [
              if (steps.length > 12 && !_showAllTimelineSteps)
                GrassBagListTile(
                  title: Text(
                    '展开更早的 ${steps.length - 12} 条步骤',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.primary),
                  ),
                  trailing: Icon(CupertinoIcons.chevron_down, size: 14, color: t.primary),
                  onTap: () => setState(() => _showAllTimelineSteps = true),
                ),
              for (final step in visibleSteps)
                if (step is ReasoningStep)
                  GrassBagListTile(
                    leading: GrassBagSquircleIcon(
                      icon: CupertinoIcons.sparkles,
                      color: t.dusk,
                      size: 30,
                      iconSize: 14,
                    ),
                    title: Text(
                      step.collapsedPreview,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13),
                    ),
                    subtitle: Text(
                      step.durationMs != null
                          ? '思考 ${(step.durationMs! / 1000).toStringAsFixed(1)}s'
                          : (state.isStreaming ? '思考中' : '已完成思考'),
                    ),
                    showChevron: true,
                    onTap: () {
                      final fullText = step.text.trim().isNotEmpty
                          ? step.text.trim()
                          : step.collapsedPreview;
                      showGrassBagSheet<void>(
                        context,
                        title: '思考过程详情',
                        subtitle: step.durationMs != null
                            ? '耗时 ${(step.durationMs! / 1000).toStringAsFixed(1)}s'
                            : '推理轨迹',
                        icon: CupertinoIcons.sparkles,
                        iconColor: t.dusk,
                        expandable: true,
                        bodyBuilder: (sheetCtx) {
                          final st = GrassBagTokens.of(sheetCtx);
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              GrassBagFresnelGlassSurface(
                                borderRadius: 16,
                                innerWell: true,
                                padding: const EdgeInsets.all(14),
                                child: SelectableText(
                                  fullText,
                                  contextMenuBuilder: buildGrassBagEditableContextMenu,
                                  style: TextStyle(fontSize: 13, height: 1.55, color: st.text),
                                ),
                              ),
                              const SizedBox(height: 12),
                              Row(
                                children: [
                                  Expanded(
                                    child: GrassBagSecondaryGlassButton(
                                      label: '引用到对话',
                                      icon: CupertinoIcons.quote_bubble,
                                      tier: state.glassTier,
                                      insideGlass: true,
                                      accentForeground: true,
                                      onTap: () {
                                        Navigator.of(sheetCtx).pop();
                                        _quoteFromWorkbenchAndReturn(
                                          fullText,
                                          sourceLabel: '思考过程',
                                        );
                                      },
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: GrassBagSecondaryGlassButton(
                                      label: '复制思考全文',
                                      icon: CupertinoIcons.doc_on_doc,
                                      tier: state.glassTier,
                                      insideGlass: true,
                                      onTap: () {
                                        Clipboard.setData(ClipboardData(text: fullText));
                                        ref
                                            .read(appProvider.notifier)
                                            .showToast('已复制思考内容', tone: ToastTone.ok);
                                        Navigator.of(sheetCtx).pop();
                                      },
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          );
                        },
                      );
                    },
                  )
                else if (step is ToolStep)
                  GrassBagListTile(
                    leading: GrassBagSquircleIcon(
                      icon: step.status == 'error'
                          ? CupertinoIcons.exclamationmark_triangle_fill
                          : CupertinoIcons.wrench_fill,
                      color: step.status == 'error' ? t.err : t.ok,
                      size: 30,
                      iconSize: 14,
                    ),
                    title: Text(
                      step.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontFamily: 'monospace', fontSize: 12.5),
                    ),
                    subtitle: Text(
                      step.durationMs != null
                          ? '${formatDurationMs(step.durationMs!)} · ${step.summary}'
                          : step.summary,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    showChevron: true,
                    onTap: () {
                      final fallbackDetail = step.summary.trim();
                      final detailFuture = step.callId.trim().isNotEmpty
                          ? ctrl.loadToolDetail(step.callId)
                          : Future<Map<String, dynamic>?>.value(null);
                      showGrassBagSheet<void>(
                        context,
                        title: step.title,
                        subtitle: [
                          step.name,
                          if (step.durationMs != null) formatDurationMs(step.durationMs!),
                          step.status,
                        ].join(' · '),
                        icon: step.status == 'error'
                            ? CupertinoIcons.exclamationmark_triangle_fill
                            : CupertinoIcons.wrench_fill,
                        iconColor: step.status == 'error' ? t.err : t.ok,
                        expandable: true,
                        bodyBuilder: (sheetCtx) {
                          final st = GrassBagTokens.of(sheetCtx);
                          return FutureBuilder<Map<String, dynamic>?>(
                            future: detailFuture,
                            builder: (ctx, snap) {
                              final loading = snap.connectionState == ConnectionState.waiting;
                              final data = snap.data;
                              final argsText = (data?['argsText']?.toString() ?? '').trim();
                              final outText = (data?['outputText']?.toString() ?? '').trim();
                              final effectiveText = outText.isNotEmpty
                                  ? outText
                                  : fallbackDetail;
                              final combinedCopy = [
                                if (argsText.isNotEmpty) '参数:\n$argsText',
                                if (effectiveText.isNotEmpty) '输出:\n$effectiveText',
                              ].join('\n\n');
                              return Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (loading)
                                    Padding(
                                      padding: const EdgeInsets.only(bottom: 10),
                                      child: Row(
                                        children: [
                                          GrassBagActivityIndicator(
                                            radius: 7,
                                            color: st.primary,
                                          ),
                                          const SizedBox(width: 8),
                                          Text(
                                            '正在加载完整参数与输出…',
                                            style: TextStyle(fontSize: 12, color: st.text3),
                                          ),
                                        ],
                                      ),
                                    ),
                                  if (argsText.isNotEmpty) ...[
                                    Padding(
                                      padding: const EdgeInsets.only(left: 4, bottom: 5),
                                      child: Text(
                                        '调用参数',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w600,
                                          color: st.text3,
                                        ),
                                      ),
                                    ),
                                    GrassBagFresnelGlassSurface(
                                      borderRadius: 16,
                                      innerWell: true,
                                      padding: const EdgeInsets.all(12),
                                      child: SelectableText(
                                        argsText,
                                        contextMenuBuilder: buildGrassBagEditableContextMenu,
                                        style: TextStyle(
                                          fontFamily: 'monospace',
                                          fontSize: 11.5,
                                          height: 1.48,
                                          color: st.text2,
                                        ),
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                  ],
                                  if (argsText.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(left: 4, bottom: 5),
                                      child: Text(
                                        '执行结果',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          fontWeight: FontWeight.w600,
                                          color: st.text3,
                                        ),
                                      ),
                                    ),
                                  GrassBagFresnelGlassSurface(
                                    borderRadius: 16,
                                    innerWell: true,
                                    padding: const EdgeInsets.all(14),
                                    child: SelectableText(
                                      effectiveText.isNotEmpty ? effectiveText : '（无详细输出）',
                                      contextMenuBuilder: buildGrassBagEditableContextMenu,
                                      style: TextStyle(
                                        fontFamily: 'monospace',
                                        fontSize: 12,
                                        height: 1.5,
                                        color: st.text,
                                      ),
                                    ),
                                  ),
                                  if (combinedCopy.isNotEmpty) ...[
                                    const SizedBox(height: 12),
                                    Row(
                                      children: [
                                        Expanded(
                                          child: GrassBagSecondaryGlassButton(
                                            label: '引用到对话',
                                            icon: CupertinoIcons.quote_bubble,
                                            tier: state.glassTier,
                                            insideGlass: true,
                                            accentForeground: true,
                                            onTap: () {
                                              final lines = effectiveText.isNotEmpty
                                                  ? effectiveText.split('\n')
                                                  : combinedCopy.split('\n');
                                              final tail = lines.length > 40
                                                  ? lines.sublist(lines.length - 40).join('\n')
                                                  : lines.join('\n');
                                              Navigator.of(sheetCtx).pop();
                                              _quoteFromWorkbenchAndReturn(
                                                '```text\n$tail\n```',
                                                sourceLabel: step.title,
                                              );
                                            },
                                          ),
                                        ),
                                        const SizedBox(width: 10),
                                        Expanded(
                                          child: GrassBagSecondaryGlassButton(
                                            label: '复制执行详情',
                                            icon: CupertinoIcons.doc_on_doc,
                                            tier: state.glassTier,
                                            insideGlass: true,
                                            onTap: () {
                                              Clipboard.setData(ClipboardData(text: combinedCopy));
                                              ref.read(appProvider.notifier).showToast(
                                                    '已复制步骤详情',
                                                    tone: ToastTone.ok,
                                                  );
                                              Navigator.of(sheetCtx).pop();
                                            },
                                          ),
                                        ),
                                      ],
                                    ),
                                  ],
                                ],
                              );
                            },
                          );
                        },
                      );
                    },
                  ),
            ],
          ),
          const SizedBox(height: 12),
        ],

        // 6. Session Environment & Quick Actions
        if (state.sessionAllowedCommandPrefixes.isNotEmpty) ...[
          GrassBagGroupedSection(
            header: '本会话已自动放行命令前缀',
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final prefix in state.sessionAllowedCommandPrefixes)
                          GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            tintColor: t.okSoft,
                            padding: const EdgeInsets.fromLTRB(10, 5, 6, 5),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  CupertinoIcons.chevron_left_slash_chevron_right,
                                  size: 12,
                                  color: t.ok,
                                ),
                                const SizedBox(width: 5),
                                Text(
                                  prefix,
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: t.text,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                GrassBagSpringTap(
                                  haptic: true,
                                  minHitWidth: 32,
                                  minHitHeight: 32,
                                  onTap: () => ctrl.revokeAllowedCommandPrefix(prefix),
                                  child: Padding(
                                    padding: const EdgeInsets.all(4),
                                    child: Icon(
                                      CupertinoIcons.xmark_circle_fill,
                                      size: 16,
                                      color: t.text3,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                    if (state.sessionAllowedCommandPrefixes.length >= 2) ...[
                      const SizedBox(height: 10),
                      Align(
                        alignment: Alignment.centerRight,
                        child: GrassBagSpringTap(
                          haptic: true,
                          minHitHeight: 36,
                          onTap: () async {
                            final ok = await showGrassBagConfirmDialog(
                              context,
                              title: '收回全部免确认命令？',
                              message: '将清空本会话已授权的所有命令前缀，后续执行需重新确认。',
                              confirmLabel: '全部收回',
                              isDestructive: true,
                            );
                            if (ok == true) {
                              ctrl.clearAllowedCommandPrefixesForActiveSession();
                            }
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                            child: Text(
                              '全部收回',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: t.err,
                              ),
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
          const SizedBox(height: 12),
        ],
        GrassBagGroupedSection(
          header: '会话环境与快捷入口',
          children: [
            GrassBagListTile(
              title: const Text('模型与思考强度', style: TextStyle(fontSize: 14)),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 165),
                    child: Text(
                      state.modelEffort.trim().isNotEmpty
                          ? '${state.modelName} · ${state.modelEffort}'
                          : state.modelName,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: t.text3),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(CupertinoIcons.chevron_right, size: 14, color: t.text3),
                ],
              ),
              onTap: () => showModelSheet(context, ref),
            ),
            if (tel.workingDirectory.isNotEmpty)
              GrassBagListTile(
                title: const Text('工作目录', style: TextStyle(fontSize: 14)),
                subtitle: Text(
                  tel.workingDirectory,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontFamily: 'monospace', fontSize: 11.5, color: t.text3),
                ),
                trailing: Icon(CupertinoIcons.doc_on_doc, size: 14, color: t.text3),
                onTap: () {
                  Clipboard.setData(ClipboardData(text: tel.workingDirectory));
                  ctrl.showToast('已复制工作目录路径', tone: ToastTone.info);
                },
              ),
            GrassBagListTile(
              title: const Text('所在主机', style: TextStyle(fontSize: 14)),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 160),
                    child: Text(
                      host.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12.5, color: t.text3),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Icon(CupertinoIcons.chevron_right, size: 14, color: t.text3),
                ],
              ),
              onTap: () => widget.onOpenHostDetail(host.id),
            ),
            GrassBagListTile(
              title: const Text('导出 Markdown', style: TextStyle(fontSize: 14)),
              subtitle: state.isTemporaryChat
                  ? Text('仅复制到剪贴板，不保存文件', style: TextStyle(fontSize: 11.5, color: t.text3))
                  : (state.activeSession == null
                      ? Text('发送首条消息后即可导出', style: TextStyle(fontSize: 11.5, color: t.text3))
                      : null),
              showChevron: state.isTemporaryChat || state.activeSession != null,
              onTap: state.isTemporaryChat
                  ? () => _showQuickExportAndShareSheet(context)
                  : (state.activeSession == null
                      ? () => ctrl.showToast('当前为新建空白对话，发送消息后即可导出', tone: ToastTone.info)
                      : () => _showQuickExportAndShareSheet(context)),
            ),
            if (!state.isTemporaryChat)
              GrassBagListTile(
                title: Text(
                  _exportingSession ? '正在打包会话归档…' : '导出完整会话归档 (ZIP)',
                  style: const TextStyle(fontSize: 14),
                ),
                subtitle: Text(
                  state.activeSession == null
                      ? '发送首条消息后即可导出归档'
                      : (host.directMode
                          ? '直连模式暂不支持 ZIP，请安装连接助手或使用 Markdown 导出'
                          : '打包完整对话、附件与分支记录'),
                  style: TextStyle(fontSize: 11.5, color: t.text3),
                ),
                trailing: _exportingSession
                    ? GrassBagActivityIndicator(radius: 8, color: t.primary)
                    : null,
                showChevron: !_exportingSession && !host.directMode && state.activeSession != null,
                onTap: _exportingSession
                    ? null
                    : () async {
                        if (state.activeSession == null) {
                          ctrl.showToast('当前为新建空白对话，发送消息后即可导出', tone: ToastTone.info);
                          return;
                        }
                        setState(() => _exportingSession = true);
                        try {
                          await ctrl.exportActiveSessionZip();
                        } finally {
                          if (mounted) setState(() => _exportingSession = false);
                        }
                      },
              ),
            GrassBagListTile(
              title: const Text('在官方网页版中打开', style: TextStyle(fontSize: 14)),
              showChevron: true,
              onTap: widget.onOpenWebUi,
            ),
          ],
        ),
      ],
    );
  }

  // ---------------------------------------------------------------------------
  // Tab 5: 子代理 (Subagent Lineage & Prompt / Interrupt)
  // ---------------------------------------------------------------------------
  Widget _buildSubagentsTab(
    BuildContext context,
    GrassBagAppState state,
    GrassBagController ctrl,
    GrassBagTokens t,
  ) {
    final teamSwitchCard = Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: GrassBagCard(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        child: Row(
          children: [
            GrassBagSquircleIcon(
              icon: CupertinoIcons.person_2_fill,
              color: t.primary,
              size: 32,
              iconSize: 15,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Agent Team 并行协作模式',
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.text),
                  ),
                  Text(
                    '复杂任务自动派生多角色子代理并行调研、编码与核验',
                    style: TextStyle(fontSize: 11.3, color: t.text3),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            GrassBagGlassSwitch(
              value: state.teamMode,
              tier: state.glassTier,
              onChanged: ctrl.setTeamMode,
            ),
          ],
        ),
      ),
    );

    if (state.subagents.isEmpty) {
      final isOffline = state.connectionPhase != ConnectionPhase.connected;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!isOffline) teamSwitchCard,
          GrassBagCard(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              isOffline ? CupertinoIcons.wifi_exclamationmark : CupertinoIcons.arrow_branch,
              size: 30,
              color: isOffline ? t.warn : t.text3,
            ),
            const SizedBox(height: 10),
            Text(
              isOffline ? '尚未连接到 DSH 主机' : '当前会话暂无并行子代理',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.text2),
            ),
            const SizedBox(height: 4),
            Text(
              isOffline
                  ? '连接在线主机后即可实时查看与操控并行子代理任务'
                  : '在对话中使用 /teamwork 或拆解复杂任务时，可在此实时查看子代理进度并追加指令',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, height: 1.4, color: t.text3),
            ),
            const SizedBox(height: 14),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.center,
              children: [
                if (isOffline)
                  GrassBagSecondaryGlassButton(
                    label: '重试连接',
                    icon: CupertinoIcons.refresh,
                    height: 36,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: state.glassTier,
                    insideGlass: true,
                    accentForeground: true,
                    onTap: () => ctrl.probeAndRefreshHost(state.activeHostId),
                  )
                else ...[
                  GrassBagSecondaryGlassButton(
                    label: '复制 /teamwork 示例',
                    icon: CupertinoIcons.doc_on_doc,
                    height: 36,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: state.glassTier,
                    insideGlass: true,
                    accentForeground: true,
                    onTap: () {
                      Clipboard.setData(
                        const ClipboardData(text: '/teamwork 并行分析项目结构、找出关键瓶颈并整理修复方案'),
                      );
                      ctrl.showToast('已复制 /teamwork 示例指令，可粘贴到输入框使用', tone: ToastTone.ok);
                    },
                  ),
                  GrassBagSecondaryGlassButton(
                    label: '刷新',
                    icon: CupertinoIcons.refresh,
                    height: 36,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: state.glassTier,
                    insideGlass: true,
                    onTap: () => unawaited(ctrl.refreshSubagentsOnly()),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        teamSwitchCard,
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '${state.subagents.length} 个子代理任务',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text3),
                ),
              ),
              GrassBagSpringTap(
                enablePointerGlow: false,
                haptic: true,
                onTap: () => unawaited(ctrl.refreshSubagentsOnly()),
                child: GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  interactive: true,
                  tintColor: t.primarySoft,
                  padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 5.5),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(CupertinoIcons.refresh, size: 12, color: t.primary),
                      const SizedBox(width: 4),
                      Text(
                        '刷新',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: t.primary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        for (final sub in state.subagents) ...[
          SubagentLineageCard(
            item: sub,
            onPrompt: (sub.status.toLowerCase() == 'running' ||
                    sub.status.toLowerCase() == 'pending' ||
                    sub.status.toLowerCase() == 'queued' ||
                    sub.status.toLowerCase() == 'waiting')
                ? () => _openSubagentPromptSheet(context, sub)
                : null,
            onInterrupt: (state.isDshConnected && sub.status.toLowerCase() == 'running')
                ? () async {
                    final ok = await showGrassBagConfirmDialog(
                      context,
                      title: '中断子代理「${sub.name}」？',
                      message: '确定强制中断该正在执行的子代理任务吗？',
                      confirmLabel: '确认中断',
                      isDestructive: true,
                    );
                    if (ok) ctrl.interruptSubagent(sub.id);
                  }
                : null,
            onInspect: sub.id.trim().isNotEmpty
                ? () {
                    ctrl.openSubagentSession(
                      sub.id,
                      childTitle: sub.name,
                      worktree: sub.worktreeBranch,
                    );
                    if (!widget.isTabletPane) Navigator.of(context).pop();
                  }
                : null,
          ),
          const SizedBox(height: 10),
        ],
      ],
    );
  }

  // ---------------- Pocket IDE Helpers: File Create/Rename, Git Commit/Branch, Checkpoints, Pricing ----------------
  ({double costUsd, double cacheSavedUsd})? _estimateSessionPricing(
    GrassBagAppState state,
    SessionTelemetry tel,
  ) {
    if (tel.totalTokens <= 0) return null;
    final svc = ModelsDevCatalogService.instance;
    if (tel.modelGroups.isNotEmpty) {
      var totalUsd = 0.0;
      var savedUsd = 0.0;
      var matchedAny = false;
      for (final g in tel.modelGroups) {
        final q = g.provider.isNotEmpty ? '${g.provider}/${g.model}' : g.model;
        final spec = svc.lookupCachedSync(q) ?? svc.lookupCachedSync(g.model);
        if (spec == null || !spec.hasPricing) continue;
        matchedAny = true;
        totalUsd += spec.estimateCostUsd(
              uncachedInputTokens: g.uncachedInputTokens,
              outputTokens: g.outputTokens,
              cacheReadTokens: g.cacheReadTokens,
              cacheWriteTokens: g.cacheWriteTokens,
            ) ??
            0.0;
        savedUsd += spec.estimateCacheSavingsUsd(cacheReadTokens: g.cacheReadTokens) ?? 0.0;
      }
      if (matchedAny) return (costUsd: totalUsd, cacheSavedUsd: savedUsd);
    }
    final fallbackModel = tel.lastModel.isNotEmpty ? tel.lastModel : state.activeModelId;
    if (fallbackModel.isEmpty) return null;
    final spec = svc.lookupCachedSync(fallbackModel);
    if (spec == null || !spec.hasPricing) return null;
    final usd = spec.estimateCostUsd(
      uncachedInputTokens: tel.uncachedInputTokens,
      outputTokens: tel.outputTokens,
      cacheReadTokens: tel.cacheReadTokens,
      cacheWriteTokens: tel.cacheWriteTokens,
    );
    if (usd == null) return null;
    final saved = spec.estimateCacheSavingsUsd(cacheReadTokens: tel.cacheReadTokens) ?? 0.0;
    return (costUsd: usd, cacheSavedUsd: saved);
  }

  void _showCreateWorkspaceFileSheet(BuildContext context) {
    final s = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final baseDir = _dirStack.isNotEmpty ? _dirStack.last.path : s.workspaceCurrentPath;
    final prefix = (baseDir.isEmpty || baseDir == '.') ? '' : '$baseDir/';
    final nameCtrl = TextEditingController(text: prefix);
    bool isFolder = false;
    showGrassBagSheet<void>(
      context,
      title: '新建文件或文件夹',
      subtitle: '直接写入当前挂载的工作区目录',
      icon: CupertinoIcons.plus_square_fill,
      bodyBuilder: (sheetCtx) => StatefulBuilder(
        builder: (sheetCtx, setModalState) {
          final tier = s.glassTier;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              GrassBagSegmentedControl(
                labels: const ['新建文件', '新建文件夹'],
                selectedIndex: isFolder ? 1 : 0,
                tier: tier,
                height: 36,
                onSelected: (idx) => setModalState(() => isFolder = idx == 1),
              ),
              const SizedBox(height: 12),
              GrassBagTextField(
                controller: nameCtrl,
                autofocus: true,
                placeholder: isFolder ? '例如 src/components' : '例如 src/utils/helper.ts',
                insideGlass: true,
                textInputAction: TextInputAction.done,
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: GrassBagSecondaryGlassButton(
                      label: '取消',
                      tier: tier,
                      insideGlass: true,
                      onTap: () => Navigator.of(sheetCtx).pop(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: GrassBagPrimaryGlassButton(
                      label: isFolder ? '创建文件夹' : '创建并编辑',
                      tier: tier,
                      insideGlass: true,
                      onTap: () async {
                        final target = nameCtrl.text.trim();
                        if (target.isEmpty) return;
                        final ok = await ctrl.mutateWorkspaceFile(
                          action: isFolder ? 'mkdir' : 'create',
                          path: target,
                        );
                        if (!sheetCtx.mounted) return;
                        if (ok) {
                          Navigator.of(sheetCtx).pop();
                          if (!isFolder && context.mounted) {
                            showWorkspaceFilePreviewSheet(
                              context,
                              path: target,
                              initialEditMode: true,
                            );
                          }
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  void _showRenameWorkspaceNodeSheet(BuildContext context, WorkspaceFileNode node) {
    final s = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final pathCtrl = TextEditingController(text: node.path);
    showGrassBagSheet<void>(
      context,
      title: '重命名 / 移动',
      subtitle: node.path,
      icon: CupertinoIcons.pencil,
      bodyBuilder: (sheetCtx) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          GrassBagTextField(
            controller: pathCtrl,
            autofocus: true,
            placeholder: '输入新的工作区相对路径…',
            insideGlass: true,
            textInputAction: TextInputAction.done,
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: GrassBagSecondaryGlassButton(
                  label: '取消',
                  tier: s.glassTier,
                  insideGlass: true,
                  onTap: () => Navigator.of(sheetCtx).pop(),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: GrassBagPrimaryGlassButton(
                  label: '确认重命名',
                  tier: s.glassTier,
                  insideGlass: true,
                  onTap: () async {
                    final nextPath = pathCtrl.text.trim();
                    if (nextPath.isEmpty || nextPath == node.path) {
                      Navigator.of(sheetCtx).pop();
                      return;
                    }
                    final ok = await ctrl.mutateWorkspaceFile(
                      action: 'rename',
                      path: node.path,
                      newPath: nextPath,
                    );
                    if (ok && sheetCtx.mounted) {
                      Navigator.of(sheetCtx).pop();
                      ctrl.showToast('已重命名为 $nextPath', tone: ToastTone.ok);
                    }
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _toggleFileStage(String filePath, {required bool unstage}) async {
    if (_busyGitPaths.contains(filePath)) return;
    setState(() => _busyGitPaths.add(filePath));
    try {
      final ctrl = ref.read(appProvider.notifier);
      if (unstage) {
        await ctrl.unstageWorkspaceGit(paths: [filePath]);
      } else {
        await ctrl.stageWorkspaceGit(paths: [filePath]);
      }
      await _refreshGitStatus();
    } finally {
      if (mounted) setState(() => _busyGitPaths.remove(filePath));
    }
  }

  Future<void> _confirmDiscardDiff(BuildContext context, WorkspaceDiffRecord diff) async {
    final ok = await showGrassBagConfirmDialog(
      context,
      title: '丢弃「${diff.path}」的改动？',
      message: '该文件未提交的修改（或未跟踪的新增文件）将被彻底还原，建议先创建代码快照。',
      confirmLabel: '确认丢弃',
      isDestructive: true,
    );
    if (!ok || !mounted) return;
    setState(() => _busyGitPaths.add(diff.path));
    try {
      await ref.read(appProvider.notifier).discardWorkspaceGit([diff.path]);
      await _refreshGitStatus();
    } finally {
      if (mounted) setState(() => _busyGitPaths.remove(diff.path));
    }
  }

  String _synthesizeSmartCommitMessage(List<WorkspaceDiffRecord> diffs) {
    if (diffs.isEmpty) return 'chore: update workspace';
    final addedOnly = diffs.every((d) => d.summary == '新增' || d.summary == '未跟踪');
    final prefix = addedOnly ? 'feat' : 'fix';
    final names = diffs
        .take(3)
        .map((d) => d.path.split('/').last)
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
    final scopeSummary = names.join(', ');
    final more = diffs.length > 3 ? ' (+${diffs.length - 3} files)' : '';
    return '$prefix: update $scopeSummary$more';
  }

  Widget _buildGitToolbarAndCheckpointsHeader(
    BuildContext context,
    GrassBagAppState state,
    GrassBagTokens t,
  ) {
    final isRepo = _gitStatus['isRepo'] == true;
    final branch = (_gitStatus['branch'] ?? 'HEAD').toString();
    final ahead = (_gitStatus['ahead'] as num?)?.toInt() ?? 0;
    final behind = (_gitStatus['behind'] as num?)?.toInt() ?? 0;
    final syncTag = [
      if (ahead > 0) '↑$ahead',
      if (behind > 0) '↓$behind',
    ].join(' ');
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          if (isRepo) ...[
            GrassBagSpringTap(
              pressedScale: 0.95,
              haptic: true,
              onTap: () => _showGitBranchSwitcherSheet(context),
              child: GrassBagFresnelGlassSurface(
                isPill: true,
                innerWell: true,
                interactive: true,
                tintColor: t.primarySoft,
                padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(CupertinoIcons.arrow_branch, size: 12.5, color: t.primary),
                    const SizedBox(width: 5),
                    Text(
                      syncTag.isNotEmpty ? '$branch · $syncTag' : branch,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.8,
                        fontWeight: FontWeight.w700,
                        color: t.primary,
                      ),
                    ),
                    const SizedBox(width: 3),
                    Icon(CupertinoIcons.chevron_down, size: 10, color: t.primary),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 6),
            if (ahead > 0)
              GrassBagSpringTap(
                enabled: !_pushingGit,
                pressedScale: 0.95,
                haptic: true,
                onTap: () async {
                  setState(() => _pushingGit = true);
                  try {
                    await ref.read(appProvider.notifier).pushWorkspaceGit();
                    await _refreshGitStatus();
                  } finally {
                    if (mounted) setState(() => _pushingGit = false);
                  }
                },
                child: GrassBagFresnelGlassSurface(
                  isPill: true,
                  innerWell: true,
                  interactive: !_pushingGit,
                  tintColor: t.okSoft,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  child: Text(
                    _pushingGit ? '推送中…' : '推送 ↑$ahead',
                    style: TextStyle(fontSize: 11.8, fontWeight: FontWeight.w600, color: t.ok),
                  ),
                ),
              ),
          ],
          const Spacer(),
          GrassBagSpringTap(
            pressedScale: 0.95,
            haptic: true,
            onTap: () => _showWorkspaceCheckpointsSheet(context),
            child: GrassBagFresnelGlassSurface(
              isPill: true,
              innerWell: true,
              interactive: true,
              padding: const EdgeInsets.symmetric(horizontal: 10.5, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(CupertinoIcons.clock_fill, size: 12.5, color: t.dusk),
                  const SizedBox(width: 4.5),
                  Text(
                    '代码快照',
                    style: TextStyle(fontSize: 11.8, fontWeight: FontWeight.w600, color: t.text),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildGitCommitWorkbenchCard(
    BuildContext context,
    GrassBagAppState state,
    GrassBagTokens t,
  ) {
    final showGitCard = _gitStatus['isRepo'] == true && state.workspaceDiffs.isNotEmpty;
    final stagedCount = (_gitStatus['stagedCount'] as num?)?.toInt() ?? 0;
    final ctrl = ref.read(appProvider.notifier);
    return GrassBagSmoothDisclosure(
      expanded: showGitCard,
      fade: false,
      child: !showGitCard
          ? const SizedBox.shrink()
          : Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: GrassBagCard(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(CupertinoIcons.checkmark_seal_fill, size: 14, color: t.primary),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            stagedCount > 0 ? 'Git 提交台（已暂存 $stagedCount 个文件）' : 'Git 快捷提交台（一键暂存全部并提交）',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              fontFeatures: const [FontFeature.tabularFigures()],
                              color: t.text,
                            ),
                          ),
                ),
                GrassBagSpringTap(
                  pressedScale: 0.94,
                  haptic: true,
                  onTap: () {
                    setState(() {
                      _commitMsgCtrl.text = _synthesizeSmartCommitMessage(state.workspaceDiffs);
                    });
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: Text(
                      '✨ 生成说明',
                      style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.primary),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            GrassBagTextField(
              controller: _commitMsgCtrl,
              placeholder: '输入 Commit 提交说明…',
              insideGlass: true,
              fontSize: 12.5,
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                GrassBagSecondaryGlassButton(
                  label: stagedCount > 0 ? '全部取消暂存' : '全部暂存',
                  height: 34,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tier: state.glassTier,
                  insideGlass: true,
                  onTap: () async {
                    if (stagedCount > 0) {
                      await ctrl.unstageWorkspaceGit(all: true);
                    } else {
                      await ctrl.stageWorkspaceGit(all: true);
                    }
                    await _refreshGitStatus();
                  },
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: GrassBagPrimaryGlassButton(
                    label: _committingGit
                        ? '提交中…'
                        : (stagedCount > 0 ? '提交已暂存 ($stagedCount)' : '暂存全部并提交'),
                    icon: CupertinoIcons.arrow_up_circle_fill,
                    height: 34,
                    tier: state.glassTier,
                    insideGlass: true,
                    enabled: !_committingGit,
                    onTap: _committingGit
                        ? null
                        : () async {
                            var msg = _commitMsgCtrl.text.trim();
                            if (msg.isEmpty) {
                              msg = _synthesizeSmartCommitMessage(state.workspaceDiffs);
                              _commitMsgCtrl.text = msg;
                            }
                            setState(() => _committingGit = true);
                            try {
                              final ok = await ctrl.commitWorkspaceGit(
                                msg,
                                stageAll: stagedCount == 0,
                              );
                              if (ok && mounted) {
                                _commitMsgCtrl.clear();
                                await _refreshGitStatus();
                              }
                            } finally {
                              if (mounted) setState(() => _committingGit = false);
                            }
                          },
                  ),
                ),
                const SizedBox(width: 6),
                GrassBagSecondaryGlassButton(
                  label: _pushingGit ? '…' : 'Push',
                  icon: CupertinoIcons.cloud_upload,
                  height: 34,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  tier: state.glassTier,
                  insideGlass: true,
                  accentForeground: true,
                  enabled: !_pushingGit,
                  onTap: _pushingGit
                      ? null
                      : () async {
                          setState(() => _pushingGit = true);
                          try {
                            await ctrl.pushWorkspaceGit();
                            await _refreshGitStatus();
                          } finally {
                            if (mounted) setState(() => _pushingGit = false);
                          }
                        },
                ),
              ],
            ),
          ],
        ),
      ),
      ),
    );
  }

  void _showGitBranchSwitcherSheet(BuildContext context) {
    final s = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final curBranch = (_gitStatus['branch'] ?? 'HEAD').toString();
    final branches = (_gitStatus['branches'] as List?)?.map((e) => e.toString()).toList() ?? <String>[];
    final newBranchCtrl = TextEditingController();
    showGrassBagSheet<void>(
      context,
      title: '切换或新建 Git 分支',
      subtitle: '当前分支：$curBranch',
      icon: CupertinoIcons.arrow_branch,
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: GrassBagTextField(
                    controller: newBranchCtrl,
                    placeholder: '输入新分支名（如 feat/mobile-ide）…',
                    insideGlass: true,
                    fontSize: 12.5,
                  ),
                ),
                const SizedBox(width: 8),
                GrassBagPrimaryGlassButton(
                  label: '新建切换',
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  tier: s.glassTier,
                  insideGlass: true,
                  onTap: () async {
                    final name = newBranchCtrl.text.trim();
                    if (name.isEmpty) return;
                    final ok = await ctrl.checkoutWorkspaceGit(name, create: true);
                    if (ok && sheetCtx.mounted) {
                      Navigator.of(sheetCtx).pop();
                      unawaited(_refreshGitStatus());
                    }
                  },
                ),
              ],
            ),
            if (branches.isNotEmpty) ...[
              const SizedBox(height: 12),
              GrassBagSheetSection(
                children: [
                  for (final b in branches)
                    GrassBagListTile(
                      leading: Icon(
                        b == curBranch ? CupertinoIcons.checkmark_circle_fill : CupertinoIcons.arrow_branch,
                        size: 16,
                        color: b == curBranch ? t.ok : t.text3,
                      ),
                      title: Text(
                        b,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontWeight: b == curBranch ? FontWeight.w700 : FontWeight.w500,
                          color: t.text,
                        ),
                      ),
                      onTap: () async {
                        if (b == curBranch) {
                          Navigator.of(sheetCtx).pop();
                          return;
                        }
                        final ok = await ctrl.checkoutWorkspaceGit(b);
                        if (ok && sheetCtx.mounted) {
                          Navigator.of(sheetCtx).pop();
                          unawaited(_refreshGitStatus());
                        }
                      },
                    ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }

  void _showWorkspaceCheckpointsSheet(BuildContext context) {
    final s = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final labelCtrl = TextEditingController();
    showGrassBagSheet<void>(
      context,
      title: '工作区代码快照 (Checkpoints)',
      subtitle: '不污染 Git 提交历史与 Stash · 包含未跟踪文件 · 回滚前自动备份',
      icon: CupertinoIcons.clock_fill,
      expandable: true,
      bodyBuilder: (sheetCtx) {
        List<Map<String, dynamic>>? items;
        bool busy = false;
        return StatefulBuilder(
          builder: (sheetCtx, setModalState) {
            final t = GrassBagTokens.of(sheetCtx);
            if (items == null && !busy) {
              busy = true;
              ctrl.listWorkspaceCheckpoints().then((loaded) {
                if (sheetCtx.mounted) {
                  setModalState(() {
                    items = loaded;
                    busy = false;
                  });
                }
              });
            }
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: GrassBagTextField(
                        controller: labelCtrl,
                        placeholder: '快照备注（可选，如「大改前备份」）…',
                        insideGlass: true,
                        fontSize: 12.5,
                      ),
                    ),
                    const SizedBox(width: 8),
                    GrassBagPrimaryGlassButton(
                      label: '创建快照',
                      icon: CupertinoIcons.plus_circle_fill,
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      tier: s.glassTier,
                      insideGlass: true,
                      enabled: !busy,
                      onTap: busy
                          ? null
                          : () async {
                              setModalState(() => busy = true);
                              await ctrl.createWorkspaceCheckpoint(label: labelCtrl.text.trim());
                              labelCtrl.clear();
                              final refreshed = await ctrl.listWorkspaceCheckpoints();
                              if (sheetCtx.mounted) {
                                setModalState(() {
                                  items = refreshed;
                                  busy = false;
                                });
                              }
                            },
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (busy && (items == null || items!.isEmpty))
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 20),
                    child: Center(child: GrassBagActivityIndicator(color: t.primary)),
                  )
                else if (items == null || items!.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 18),
                    child: Text(
                      '当前 Git 工作区暂无快照。让 AI 大幅重构前点一次「创建快照」，随时可一键无损回滚全部代码！',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12.3, color: t.text3),
                    ),
                  )
                else
                  GrassBagSheetSection(
                    children: [
                      for (final ckpt in items!)
                        () {
                          final id = ckpt['id']?.toString() ?? '';
                          final label = ckpt['label']?.toString() ?? id;
                          final branch = ckpt['branch']?.toString() ?? '';
                          final ts = (ckpt['createdAt'] as num?)?.toInt() ?? 0;
                          final dt = ts > 0 ? DateTime.fromMillisecondsSinceEpoch(ts) : null;
                          final timeStr = dt != null
                              ? '${dt.month}/${dt.day} ${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}'
                              : '';
                          return GrassBagListTile(
                            leading: GrassBagSquircleIcon(
                              icon: CupertinoIcons.clock,
                              color: t.dusk,
                              size: 32,
                              iconSize: 15,
                            ),
                            title: Text(label, style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                            subtitle: Text([if (branch.isNotEmpty) branch, if (timeStr.isNotEmpty) timeStr].join(' · ')),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                GrassBagSecondaryGlassButton(
                                  label: '回滚',
                                  height: 30,
                                  padding: const EdgeInsets.symmetric(horizontal: 10),
                                  tier: s.glassTier,
                                  insideGlass: true,
                                  accentForeground: true,
                                  onTap: () async {
                                    final ok = await showGrassBagConfirmDialog(
                                      sheetCtx,
                                      title: '回滚到此代码快照？',
                                      message: '工作区将恢复至「$label」时的完整状态（回滚前会自动创建一份当前状态的备份快照）。',
                                      confirmLabel: '立即回滚',
                                    );
                                    if (!ok || !sheetCtx.mounted) return;
                                    final done = await ctrl.restoreWorkspaceCheckpoint(id);
                                    if (done && sheetCtx.mounted) {
                                      Navigator.of(sheetCtx).pop();
                                      unawaited(_refreshGitStatus());
                                    }
                                  },
                                ),
                                const SizedBox(width: 4),
                                GrassBagSpringTap(
                                  onTap: () async {
                                    await ctrl.deleteWorkspaceCheckpoint(id);
                                    final refreshed = await ctrl.listWorkspaceCheckpoints();
                                    if (sheetCtx.mounted) {
                                      setModalState(() => items = refreshed);
                                    }
                                  },
                                  child: Padding(
                                    padding: const EdgeInsets.all(6),
                                    child: Icon(CupertinoIcons.trash, size: 14.5, color: t.text3),
                                  ),
                                ),
                              ],
                            ),
                          );
                        }(),
                    ],
                  ),
              ],
            );
          },
        );
      },
    );
  }
}

/// Unified Apple iOS 26/27 Liquid Glass action pill used in the Workbench action row.
/// Keeps identical optical translucency, 0.5px 135° Fresnel specular highlight rim, and
/// capsule geometry across neutral, accent (`导出 MD` / `导出 Markdown`), and destructive actions.
class _LiquidGlassActionPill extends StatelessWidget {
  const _LiquidGlassActionPill({
    required this.label,
    required this.onTap,
    this.icon,
    this.height = 34,
    this.accentForeground = false,
    this.destructive = false,
    this.enabled = true,
  });

  final String label;
  final VoidCallback? onTap;
  final IconData? icon;
  final double height;
  final bool accentForeground;
  final bool destructive;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final active = enabled && onTap != null;
    final compact = height <= 34;
    final fg = destructive
        ? (t.isDark ? const Color(0xFFFF8F8B) : t.err)
        : (accentForeground ? (t.isDark ? t.primaryHi : t.primary) : t.text);
    final Color surfaceTint;
    if (destructive) {
      surfaceTint = t.isDark
          ? Color.lerp(Colors.white, t.err, 0.36)!.withValues(alpha: 0.14)
          : Color.lerp(Colors.white, t.err, 0.10)!.withValues(alpha: 0.68);
    } else if (accentForeground) {
      surfaceTint = t.isDark
          ? Color.lerp(Colors.white, t.primary, 0.34)!.withValues(alpha: 0.16)
          : Color.lerp(Colors.white, t.primary, 0.11)!.withValues(alpha: 0.72);
    } else {
      surfaceTint = t.isDark
          ? Colors.white.withValues(alpha: 0.085)
          : Colors.white.withValues(alpha: 0.66);
    }
    final clampedScaler = compact
        ? MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.2)
        : null;

    return Semantics(
      button: true,
      enabled: active,
      label: label,
      child: Opacity(
        opacity: active ? 1.0 : 0.48,
        child: GrassBagSpringTap(
          enabled: active,
          enablePointerGlow: false,
          haptic: false,
          pressedScale: 0.97,
          onTap: () {
            if (!active) return;
            if (destructive) {
              GrassBagHaptics.destructive();
            } else {
              GrassBagHaptics.selection();
            }
            onTap?.call();
          },
          child: GrassBagFresnelGlassSurface(
            isPill: true,
            elevated: false,
            interactive: active,
            paintTopSheen: true,
            height: height,
            alignment: Alignment.center,
            padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 12),
            tintColor: surfaceTint,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (icon != null) ...[
                  Icon(icon, size: compact ? 14 : 15.5, color: fg),
                  SizedBox(width: compact ? 4.5 : 6),
                ],
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textScaler: clampedScaler,
                    style: TextStyle(
                      fontSize: compact ? 12.2 : 13.2,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -0.15,
                      color: fg,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Isolated 4Hz telemetry header card so streaming speed/token updates NEVER rebuild
/// the active Files / Diffs / Terminal / Progress / Subagents workbench tabs below.
class _WorkbenchTelemetryCard extends ConsumerWidget {
  const _WorkbenchTelemetryCard({
    required this.isTimelineTab,
    required this.onOpenTimeline,
    this.onOpenDiffs,
  });

  final bool isTimelineTab;
  final VoidCallback onOpenTimeline;
  final VoidCallback? onOpenDiffs;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          sessionTitle: s.activeSession?.title ?? '新对话',
          modelShort: s.modelShort,
          tel: s.sessionTelemetry,
          contextPct: s.contextPct,
          contextUsedK: s.contextUsedK,
          contextMaxK: s.contextMaxK,
          isStreaming: s.isStreaming,
          diffsLen: s.workspaceDiffs.length,
          turnsLen: s.turns.length,
        ),
      ),
    );
    final t = GrassBagTokens.of(context);
    final tel = slice.tel;
    final totalSteps = tel.stepsCount > 0
        ? tel.stepsCount
        : ref.read(appProvider).turns.fold<int>(0, (acc, turn) => acc + turn.steps.length);
    final tps = tel.effectiveTps;
    final speedLabel = tps != null ? '${tps.toStringAsFixed(tps >= 100 ? 0 : 1)} t/s' : '--';
    final avgTtft = tel.avgTtftMs;
    final speedSub = slice.isStreaming && tel.liveTps != null
        ? '实时生成中'
        : (avgTtft != null ? '首字 ${formatDurationMs(avgTtft)}' : '首字延迟 --');
    final hitRate = tel.cacheHitRate;
    final cacheLabel = hitRate != null ? '${(hitRate * 100).toStringAsFixed(1)}%' : '--';
    final cacheSub = tel.cacheReadTokens > 0
        ? '读取 ${formatCompactTokens(tel.cacheReadTokens)}'
        : '暂无缓存';
    final totalTokLabel = tel.totalTokens > 0 ? formatCompactTokens(tel.totalTokens) : '--';
    final totalTokSub = tel.outputTokens > 0
        ? '输出 ${formatCompactTokens(tel.outputTokens)}'
        : '等待首轮';
    final ctxColor = slice.contextPct >= 85
        ? t.err
        : (slice.contextPct >= 65 ? t.warn : t.primary);

    final glassSurfaceTint = t.isDark
        ? Colors.white.withValues(alpha: 0.085)
        : Colors.white.withValues(alpha: 0.72);

    if (!isTimelineTab) {
      // Compact 1-line Apple Liquid Glass header platter: high-translucency glass + 0.5px
      // 135° Fresnel specular highlight rim + top sheen, zero heavy/muddy drop shadow.
      return GrassBagSpringTap(
        enablePointerGlow: false,
        haptic: true,
        pressedScale: 0.99,
        onTap: onOpenTimeline,
        child: GrassBagFresnelGlassSurface(
          borderRadius: 19,
          elevated: false,
          interactive: true,
          paintTopSheen: true,
          tintColor: glassSurfaceTint,
          padding: const EdgeInsets.fromLTRB(13, 10, 12, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      slice.sessionTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.text),
                    ),
                  ),
                  const SizedBox(width: 8),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 118),
                    child: GrassBagFresnelGlassSurface(
                      isPill: true,
                      innerWell: true,
                      tintColor: t.primarySoft,
                      padding: const EdgeInsets.symmetric(horizontal: 7.5, vertical: 2),
                      child: Text(
                        tel.lastModel.isNotEmpty ? tel.lastModel : slice.modelShort,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10.2,
                          fontWeight: FontWeight.w600,
                          color: t.primary,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '上下文 ${slice.contextPct}%${tps != null ? ' · $speedLabel' : ''}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: slice.contextPct >= 65 ? ctxColor : t.text2,
                    ),
                  ),
                  const SizedBox(width: 3),
                  Icon(CupertinoIcons.chevron_right, size: 11.5, color: t.text3),
                ],
              ),
              const SizedBox(height: 7),
              _StackedContextBar(
                telemetry: tel,
                contextPct: slice.contextPct,
                height: 3.5,
              ),
            ],
          ),
        ),
      );
    }

    return GrassBagSpringTap(
      enabled: !isTimelineTab,
      enablePointerGlow: false,
      haptic: true,
      pressedScale: 0.99,
      onTap: onOpenTimeline,
      child: GrassBagFresnelGlassSurface(
        borderRadius: 24,
        elevated: false,
        interactive: !isTimelineTab,
        paintTopSheen: true,
        tintColor: glassSurfaceTint,
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    slice.sessionTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: t.text),
                  ),
                ),
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 132),
                  child: GrassBagFresnelGlassSurface(
                    isPill: true,
                    innerWell: true,
                    tintColor: t.primarySoft,
                    padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 2.5),
                    child: Text(
                      tel.lastModel.isNotEmpty ? tel.lastModel : slice.modelShort,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10.5,
                        fontWeight: FontWeight.w600,
                        color: t.primary,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            MediaQuery.withClampedTextScaling(
              maxScaleFactor: 1.25,
              child: Column(
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: _MetricTile(
                          title: '生成速度',
                          value: speedLabel,
                          label: speedSub,
                          accentColor: (slice.isStreaming && tel.liveTps != null) ? t.ok : null,
                        ),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: _MetricTile(
                          title: '缓存命中',
                          value: cacheLabel,
                          label: cacheSub,
                          accentColor: hitRate != null && hitRate >= 0.6 ? t.ok : null,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 7),
                  Row(
                    children: [
                      Expanded(
                        child: _MetricTile(
                          title: '累计用量',
                          value: totalTokLabel,
                          label: totalTokSub,
                        ),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: _MetricTile(
                          title: '上下文',
                          value: '${slice.contextPct}%',
                          label: '${slice.contextUsedK}k / ${slice.contextMaxK}k',
                          accentColor: slice.contextPct >= 65 ? ctxColor : null,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 9),
            _StackedContextBar(
              telemetry: tel,
              contextPct: slice.contextPct,
              height: 5,
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                if (onOpenDiffs != null) ...[
                  GrassBagSpringTap(
                    haptic: true,
                    enablePointerGlow: false,
                    onTap: onOpenDiffs!,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Text(
                        '改动 ${slice.diffsLen}',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: slice.diffsLen > 0 ? FontWeight.w600 : FontWeight.w400,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: slice.diffsLen > 0 ? t.primary : t.text3,
                        ),
                      ),
                    ),
                  ),
                  Text(
                    ' · ',
                    style: TextStyle(fontSize: 11, color: t.text3),
                  ),
                ],
                Expanded(
                  child: Text(
                    '${onOpenDiffs == null ? '改动 ${slice.diffsLen} · ' : ''}步骤 $totalSteps · 轮次 ${tel.turnsCount > 0 ? tel.turnsCount : slice.turnsLen}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: t.text3,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  isTimelineTab ? '详细统计' : '详细统计 ›',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: isTimelineTab ? t.text3 : t.primary,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _MetricTile extends StatelessWidget {
  const _MetricTile({
    this.title,
    required this.value,
    required this.label,
    this.accentColor,
  });
  final String? title;
  final String value;
  final String label;
  final Color? accentColor;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    // Calm Apple WWDC25 Layer-1 concentric tonal well (`24pt` outer card - `12..14px` inset = `12pt`
    // continuous superellipse) without 5 nested wireframe Fresnel rings inside one telemetry card!
    final fillColor = accentColor != null
        ? accentColor!.withValues(alpha: t.isDark ? 0.13 : 0.085)
        : (t.isDark
            ? Colors.white.withValues(alpha: 0.055)
            : Colors.black.withValues(alpha: 0.032));
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
      decoration: ShapeDecoration(
        color: fillColor,
        shape: RoundedSuperellipseBorder(
          borderRadius: BorderRadius.circular(12),
          side: isSolid
              ? BorderSide(color: t.sep, width: 0.6)
              : (accentColor != null
                  ? BorderSide(
                      color: accentColor!.withValues(alpha: t.isDark ? 0.24 : 0.16),
                      width: 0.5,
                    )
                  : BorderSide.none),
        ),
      ),
      child: Column(
        children: [
          if (title != null) ...[
            Text(
              title!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w500, color: t.text3),
            ),
            const SizedBox(height: 2),
          ],
          Text(
            value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 15.5,
              fontWeight: FontWeight.w700,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: accentColor ?? t.text,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 10.5, color: t.text3),
          ),
        ],
      ),
    );
  }
}

class _TelemetryKvRow extends StatelessWidget {
  const _TelemetryKvRow({
    required this.label,
    required this.value,
    this.subValue,
    this.dotColor,
    this.emphasize = false,
  });

  final String label;
  final String value;
  final String? subValue;
  final Color? dotColor;
  final bool emphasize;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3.5),
      child: Row(
        children: [
          if (dotColor != null) ...[
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
            ),
            const SizedBox(width: 7),
          ],
          Expanded(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: emphasize ? 12.5 : 12,
                fontWeight: emphasize ? FontWeight.w600 : FontWeight.w400,
                color: emphasize ? t.text : t.text2,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            value,
            style: TextStyle(
              fontSize: emphasize ? 13 : 12.2,
              fontWeight: FontWeight.w600,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: emphasize ? t.primary : t.text,
            ),
          ),
          if (subValue != null && subValue!.isNotEmpty && subValue != value) ...[
            const SizedBox(width: 5),
            Text(
              '($subValue)',
              style: TextStyle(
                fontSize: 10.5,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: t.text3,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _StackedContextBar extends StatelessWidget {
  const _StackedContextBar({
    required this.telemetry,
    required this.contextPct,
    this.height = 8,
  });

  final SessionTelemetry telemetry;
  final int contextPct;
  final double height;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final win = telemetry.contextWindow;
    final hasBreakdown = win > 0 &&
        (telemetry.systemTokens + telemetry.toolsTokens + telemetry.messageTokens) > 0;
    if (!hasBreakdown) {
      final fillColor = contextPct >= 85
          ? t.err
          : (contextPct >= 65 ? t.warn : t.primary);
      return GrassBagProgressBar(
        value: (contextPct / 100.0).clamp(0.0, 1.0),
        height: height,
        color: fillColor,
      );
    }

    final sys = telemetry.systemTokens.clamp(0, win);
    final tools = telemetry.toolsTokens.clamp(0, win);
    final msgs = telemetry.messageTokens.clamp(0, win);
    final other = telemetry.otherContextTokens.clamp(0, win);
    final used = (sys + tools + msgs + other).clamp(0, win);
    final rem = (win - used).clamp(0, win);

    return Container(
      height: height,
      decoration: ShapeDecoration(
        color: t.fill2,
        shape: const StadiumBorder(),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Row(
            children: [
              if (sys > 0)
                Expanded(flex: sys, child: Container(color: t.dusk)),
              if (tools > 0)
                Expanded(flex: tools, child: Container(color: t.ok)),
              if (msgs > 0)
                Expanded(flex: msgs, child: Container(color: t.primary)),
              if (other > 0)
                Expanded(
                  flex: other,
                  child: Container(color: t.text3.withValues(alpha: 0.45)),
                ),
              if (rem > 0)
                Expanded(flex: rem, child: const SizedBox.shrink()),
            ],
          ),
          IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.white.withValues(alpha: t.isDark ? 0.24 : 0.36),
                    Colors.transparent,
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _UnifiedDiffCodeBox extends StatefulWidget {
  const _UnifiedDiffCodeBox({
    required this.diffText,
    this.maxPreviewLines,
  });
  final String diffText;
  final int? maxPreviewLines;

  @override
  State<_UnifiedDiffCodeBox> createState() => _UnifiedDiffCodeBoxState();
}

class _UnifiedDiffCodeBoxState extends State<_UnifiedDiffCodeBox> {
  List<String> _lines = const [];
  bool _clipped = false;
  int _hiddenCount = 0;
  double _contentWidth = 280.0;

  void _rebuildCache() {
    final allLines = widget.diffText.split('\n');
    final maxLines = widget.maxPreviewLines;
    _clipped = maxLines != null && allLines.length > maxLines;
    _lines = _clipped ? allLines.sublist(0, maxLines) : allLines;
    _hiddenCount = _clipped ? allLines.length - _lines.length : 0;
    var maxPx = 280.0;
    for (final l in _lines) {
      final px = estimateMonospaceLinePx(l, fontSize: 11.5) + 28.0;
      if (px > maxPx) maxPx = px;
    }
    _contentWidth = maxPx.clamp(280.0, 3200.0);
  }

  @override
  void initState() {
    super.initState();
    _rebuildCache();
  }

  @override
  void didUpdateWidget(covariant _UnifiedDiffCodeBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.diffText != widget.diffText ||
        oldWidget.maxPreviewLines != widget.maxPreviewLines) {
      _rebuildCache();
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final lines = _lines;
    final clipped = _clipped;
    final textScale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 2.0);
    final contentWidth = (_contentWidth * textScale).clamp(280.0, 4800.0);

    final horizontalView = LayoutBuilder(
      builder: (_, box) {
        final effectiveWidth = math.max(box.maxWidth, contentWidth);
        // SelectionArea strictly OUTSIDE horizontal scroller so Android horizontal drag never stalls!
        return SelectionArea(
          contextMenuBuilder: buildGrassBagSelectableContextMenu,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            child: SizedBox(
              width: effectiveWidth,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final rawLine in lines)
                    () {
                      final line = expandTabs(rawLine);
                      final isAdd = line.startsWith('+') && !line.startsWith('+++');
                      final isDel = line.startsWith('-') && !line.startsWith('---');
                      final isHunk = line.startsWith('@@');
                      return Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                        color: isAdd
                            ? (t.isDark ? const Color(0x2834D399) : const Color(0x1D117A4B))
                            : (isDel
                                ? (t.isDark ? const Color(0x28F87171) : const Color(0x1DA6302C))
                                : (isHunk
                                    ? (t.isDark ? const Color(0x203B82F6) : const Color(0x142563EB))
                                    : Colors.transparent)),
                        child: Text(
                          line,
                          softWrap: false,
                          overflow: TextOverflow.visible,
                          style: TextStyle(
                            fontFamily: 'monospace',
                            fontSize: 11.5,
                            height: 1.42,
                            fontWeight: isHunk ? FontWeight.w600 : FontWeight.w400,
                            color: isHunk
                                ? (t.isDark ? const Color(0xFF60A5FA) : const Color(0xFF2563EB))
                                : (isAdd
                                    ? (t.isDark ? const Color(0xFF6EE7B7) : const Color(0xFF0D7A4F))
                                    : (isDel
                                        ? (t.isDark ? const Color(0xFFFCA5A5) : const Color(0xFFA6302C))
                                        : t.codeFg)),
                          ),
                        ),
                      );
                    }(),
                  if (clipped)
                    Padding(
                      padding: const EdgeInsets.only(left: 5, top: 4),
                      child: Text(
                        '… 还有 $_hiddenCount 行，点击下方全屏查看',
                        style: TextStyle(
                          fontSize: 11,
                          color: t.isDark ? const Color(0xFF8294AC) : t.text3,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );

    final diffTier = resolveAmbientGlassTier(context);
    final diffSolid = diffTier == GrassBagGlassTier.solid;
    final diffBox = ClipRSuperellipse(
      borderRadius: BorderRadius.circular(14),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: ShapeDecoration(
          color: t.codeBg,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(14),
            side: diffSolid
                ? BorderSide(
                    color: t.isDark ? Colors.white.withValues(alpha: 0.09) : t.sep,
                    width: 0.65,
                  )
                : BorderSide.none,
          ),
        ),
        child: horizontalView,
      ),
    );

    return RepaintBoundary(
      child: diffSolid
          ? diffBox
          : CustomPaint(
              foregroundPainter: GrassBagFresnelRimPainter(
                isDark: t.isDark,
                borderRadius: 14,
                accent: t.isDark ? t.primaryHi : null,
                innerWell: true,
                frosted: diffTier == GrassBagGlassTier.frosted,
                paintTopSheen: false,
                strokeWidth: 0.8,
              ),
              child: diffBox,
            ),
    );
  }
}

const _goalChangedMessage = '会话或目标已变化，请重新打开目标核对后再操作';

// The editor and confirmation can outlive the selection. In particular, an
// updated goal can reuse the same ID. Never substitute its newer revision.
bool _goalStillSelected(GrassBagAppState state, ChatSessionScope owner, SessionGoalRecord? selected) =>
    state.chatScope == owner &&
    (selected == null ? !state.goals.any((g) => !g.isCompleted) : state.goals.contains(selected));

class _AddGoalSheetBody extends ConsumerStatefulWidget {
  const _AddGoalSheetBody({required this.owner, this.existing});

  final ChatSessionScope owner;
  final SessionGoalRecord? existing;

  @override
  ConsumerState<_AddGoalSheetBody> createState() => _AddGoalSheetBodyState();
}

class _AddGoalSheetBodyState extends ConsumerState<_AddGoalSheetBody> {
  late final TextEditingController _titleCtrl;
  late final TextEditingController _criteriaCtrl;
  final FocusNode _criteriaFocus = FocusNode();
  bool _saving = false;
  String? _err;

  @override
  void initState() {
    super.initState();
    _titleCtrl = TextEditingController(text: widget.existing?.title ?? '');
    _criteriaCtrl = TextEditingController(text: widget.existing?.criteria ?? '');
  }

  @override
  void dispose() {
    _titleCtrl.dispose();
    _criteriaCtrl.dispose();
    _criteriaFocus.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final title = _titleCtrl.text.trim();
    if (title.isEmpty) {
      setState(() => _err = '请输入目标名称');
      return;
    }
    if (!_goalStillSelected(ref.read(appProvider), widget.owner, widget.existing)) {
      setState(() => _err = _goalChangedMessage);
      return;
    }
    setState(() {
      _saving = true;
      _err = null;
    });
    final ctrl = ref.read(appProvider.notifier);
    final err = widget.existing != null
        ? await ctrl.editGoal(widget.existing!.id, title, _criteriaCtrl.text)
        : await ctrl.addGoal(title, _criteriaCtrl.text);
    if (!mounted) return;
    if (err != null && err.isNotEmpty) {
      setState(() {
        _saving = false;
        _err = err;
      });
      return;
    }
    Navigator.of(context).pop();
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
          controller: _titleCtrl,
          autofocus: true,
          insideGlass: true,
          textInputAction: TextInputAction.next,
          onSubmitted: (_) => _criteriaFocus.requestFocus(),
          hasError: _err != null,
          onChanged: (_) {
            if (_err != null) setState(() => _err = null);
          },
          placeholder: '目标名称，例如：完成 PDF 导出全链路验证',
          fontSize: 14,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        ),
        if (_err != null) ...[
          const SizedBox(height: 6),
          Text(_err!, style: TextStyle(fontSize: 12, color: t.err)),
        ],
        const SizedBox(height: 10),
        GrassBagTextField(
          controller: _criteriaCtrl,
          focusNode: _criteriaFocus,
          insideGlass: true,
          minLines: 2,
          maxLines: 3,
          placeholder: '验收标准（例如：全部单测通过、无警告、已出高清样张）',
          fontSize: 13.5,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        ),
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '取消',
                tier: tier,
                insideGlass: true,
                onTap: () => Navigator.of(context).pop(),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: _saving
                    ? '保存中…'
                    : (widget.existing != null ? '保存目标' : '创建目标'),
                tier: tier,
                insideGlass: true,
                enabled: !_saving,
                onTap: () => unawaited(_submit()),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

class _SubagentPromptSheetBody extends ConsumerStatefulWidget {
  const _SubagentPromptSheetBody({
    required this.sub,
    this.onDraftChanged,
  });

  final SubagentItem sub;
  final ValueChanged<bool>? onDraftChanged;

  @override
  ConsumerState<_SubagentPromptSheetBody> createState() => _SubagentPromptSheetBodyState();
}

class _SubagentPromptSheetBodyState extends ConsumerState<_SubagentPromptSheetBody> {
  final TextEditingController _textCtrl = TextEditingController();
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
          maxLines: 3,
          hasError: _err != null,
          onChanged: (v) {
            widget.onDraftChanged?.call(v.trim().isNotEmpty);
            if (_err != null) setState(() => _err = null);
          },
          placeholder: '输入要追加给该子代理的指令…',
          fontSize: 14,
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        ),
        if (_err != null) ...[
          const SizedBox(height: 6),
          Text(_err!, style: TextStyle(fontSize: 12, color: t.err)),
        ],
        const SizedBox(height: 14),
        Row(
          children: [
            Expanded(
              child: GrassBagSecondaryGlassButton(
                label: '取消',
                tier: tier,
                insideGlass: true,
                onTap: _sending ? null : () => Navigator.of(context).pop(),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: GrassBagPrimaryGlassButton(
                label: _sending ? '发送中…' : '发送',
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
