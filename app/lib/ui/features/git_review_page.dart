import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../services/native_bridge.dart';
import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/feature_state_widgets.dart';
import '../common/grassbag_sheets.dart';

/// Capability-driven native Apple Liquid Glass Pocket Git Review & PR Workbench
/// (`capabilities.gitReviewWorkbench`).
///
/// Features:
/// - Top repo / branch / worktree switcher capsules + GitHub auth badge + optional Linear issue card
/// - Staged & Unstaged file groups with one-tap Stage / Unstage / Revert and expandable
///   line-numbered red/green unified Diff viewer
/// - Bottom Liquid Glass shipping panel: Commit message composer, one-tap Commit, Push,
///   and GitHub Pull Request card / Create PR workflow.
class GitReviewPage extends ConsumerStatefulWidget {
  const GitReviewPage({
    super.key,
    this.initialCwd,
    this.initialLinearIssueId,
    this.initialExpandedDiffPath,
    this.gitReviewPortOverride,
    this.onLaunchExternalUrl,
  });

  final String? initialCwd;
  final String? initialLinearIssueId;
  final String? initialExpandedDiffPath;
  final KernelGitReviewPort? gitReviewPortOverride;
  final Future<void> Function(Uri url)? onLaunchExternalUrl;

  @override
  ConsumerState<GitReviewPage> createState() => _GitReviewPageState();
}

class _GitReviewPageState extends ConsumerState<GitReviewPage> {
  bool _loading = true;
  String? _loadError;
  String _cwd = '';

  KernelGitStatus _status = const KernelGitStatus();
  List<KernelGitBranch> _branches = const <KernelGitBranch>[];
  List<String> _baseBranches = const <String>['main'];
  List<KernelGitWorktree> _worktrees = const <KernelGitWorktree>[];
  List<KernelGitReviewFile> _files = const <KernelGitReviewFile>[];
  KernelGitShipInfo _shipInfo = const KernelGitShipInfo();
  KernelGitHubAuthStatus _ghAuth = const KernelGitHubAuthStatus();
  KernelGitPullRequest? _activePr;
  KernelLinearIssuePreview? _linearIssue;

  final Map<String, KernelGitFileDiff> _diffCache = <String, KernelGitFileDiff>{};
  final Set<String> _expandedKeys = <String>{};
  final Set<String> _loadingDiffKeys = <String>{};
  final Set<String> _busyKeys = <String>{};

  final TextEditingController _commitMsgCtrl = TextEditingController();
  bool _committing = false;
  bool _pushing = false;

  @override
  void initState() {
    super.initState();
    final stateCwd = ref.read(appProvider).activeWorkspaceItem?.path ?? '';
    _cwd = (widget.initialCwd != null && widget.initialCwd!.trim().isNotEmpty)
        ? widget.initialCwd!.trim()
        : (stateCwd.isNotEmpty ? stateCwd : '.');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_loadAll());
    });
  }

  @override
  void dispose() {
    _commitMsgCtrl.dispose();
    super.dispose();
  }

  KernelGitReviewPort? _resolvePort() =>
      widget.gitReviewPortOverride ??
      ref.read(appProvider.notifier).gitReviewPort;

  String _fileDiffKey(KernelGitReviewFile f) =>
      '${f.staged ? 'staged' : 'unstaged'}:${f.path}';

  Future<void> _loadAll({bool silent = false}) async {
    final port = _resolvePort();
    if (port == null) {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = null;
        });
      }
      return;
    }
    if (!silent && mounted) {
      setState(() {
        _loading = true;
        _loadError = null;
      });
    }
    try {
      final results = await Future.wait<Object?>(<Future<Object?>>[
        port.loadStatus(cwd: _cwd),
        port
            .listBranches(cwd: _cwd)
            .catchError((_) => const <KernelGitBranch>[]),
        port
            .listBaseBranches(cwd: _cwd)
            .catchError((_) => const <String>['main']),
        port
            .listWorktrees(cwd: _cwd)
            .catchError((_) => const <KernelGitWorktree>[]),
        port
            .listReviewFiles(cwd: _cwd)
            .catchError((_) => const <KernelGitReviewFile>[]),
        port
            .loadShipInfo(cwd: _cwd)
            .catchError((_) => const KernelGitShipInfo()),
        port
            .loadGitHubAuth(cwd: _cwd)
            .catchError((_) => const KernelGitHubAuthStatus()),
        port.loadGitHubPr(cwd: _cwd).catchError((_) => null),
        if (widget.initialLinearIssueId != null &&
            widget.initialLinearIssueId!.isNotEmpty)
          port
              .loadLinearIssue(widget.initialLinearIssueId!)
              .catchError((_) => null),
      ]);
      if (!mounted) return;
      final status = results[0] as KernelGitStatus;
      final branches = results[1] as List<KernelGitBranch>;
      final baseBranches = results[2] as List<String>;
      final worktrees = results[3] as List<KernelGitWorktree>;
      final files = results[4] as List<KernelGitReviewFile>;
      final shipInfo = results[5] as KernelGitShipInfo;
      final ghAuth = results[6] as KernelGitHubAuthStatus;
      final activePr = results[7] as KernelGitPullRequest?;
      final linearIssue =
          results.length > 8 ? results[8] as KernelLinearIssuePreview? : null;

      setState(() {
        _status = status;
        _branches = branches;
        _baseBranches =
            baseBranches.isNotEmpty ? baseBranches : const <String>['main'];
        _worktrees = worktrees;
        _files = files;
        _shipInfo = shipInfo;
        _ghAuth = ghAuth;
        _activePr = activePr;
        if (linearIssue != null) _linearIssue = linearIssue;
        _loading = false;
        _loadError = null;
      });

      if (widget.initialExpandedDiffPath != null) {
        final target = files
            .where((f) => f.path == widget.initialExpandedDiffPath)
            .firstOrNull;
        if (target != null && !_expandedKeys.contains(_fileDiffKey(target))) {
          await _toggleExpandFile(target);
        }
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadError = e.toString();
      });
    }
  }

  Future<void> _toggleExpandFile(KernelGitReviewFile file) async {
    final key = _fileDiffKey(file);
    if (_expandedKeys.contains(key)) {
      setState(() => _expandedKeys.remove(key));
      return;
    }
    setState(() => _expandedKeys.add(key));
    if (_diffCache.containsKey(key)) return;

    final port = _resolvePort();
    if (port == null) return;
    setState(() => _loadingDiffKeys.add(key));
    try {
      final diff = await port.loadFileDiff(
        cwd: _cwd,
        path: file.path,
        staged: file.staged,
      );
      if (!mounted) return;
      setState(() {
        _diffCache[key] = diff;
        _loadingDiffKeys.remove(key);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingDiffKeys.remove(key));
      ref.read(appProvider.notifier).showToast('读取 Diff 失败：$e',
          tone: ToastTone.error);
    }
  }

  Future<void> _stageOrUnstage(KernelGitReviewFile file) async {
    final port = _resolvePort();
    final key = _fileDiffKey(file);
    if (port == null || _busyKeys.contains(key)) return;
    setState(() => _busyKeys.add(key));
    try {
      if (file.staged) {
        await port.unstageFiles(cwd: _cwd, paths: [file.path]);
      } else {
        await port.stageFiles(cwd: _cwd, paths: [file.path]);
      }
      if (!mounted) return;
      setState(() {
        _busyKeys.remove(key);
        _diffCache.clear();
      });
      await _loadAll(silent: true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove(key));
      ref.read(appProvider.notifier).showToast('暂存操作失败：$e',
          tone: ToastTone.error);
    }
  }

  Future<void> _revertFile(KernelGitReviewFile file) async {
    final port = _resolvePort();
    if (port == null) return;
    final ok = await showGrassBagConfirmDialog(
      context,
      title: '撤销文件修改？',
      message: '将丢弃 ${file.path} 的未提交改动并恢复至 HEAD，此操作不可撤销。',
      confirmLabel: '确认撤销',
      isDestructive: true,
    );
    if (!ok || !mounted) return;
    final key = _fileDiffKey(file);
    setState(() => _busyKeys.add(key));
    try {
      await port.revertFiles(cwd: _cwd, paths: [file.path]);
      if (!mounted) return;
      setState(() {
        _busyKeys.remove(key);
        _diffCache.clear();
      });
      ref.read(appProvider.notifier).showToast('已撤销 ${file.path}',
          tone: ToastTone.info);
      await _loadAll(silent: true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _busyKeys.remove(key));
      ref.read(appProvider.notifier).showToast('撤销失败：$e', tone: ToastTone.error);
    }
  }

  Future<void> _commitChanges() async {
    final port = _resolvePort();
    final msg = _commitMsgCtrl.text.trim();
    if (port == null || _committing || msg.isEmpty) return;
    setState(() => _committing = true);
    try {
      final res = await port.commit(cwd: _cwd, message: msg);
      if (!mounted) return;
      _commitMsgCtrl.clear();
      setState(() {
        _committing = false;
        _diffCache.clear();
      });
      ref.read(appProvider.notifier).showToast('Commit 成功：$res',
          tone: ToastTone.ok);
      await _loadAll(silent: true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _committing = false);
      ref.read(appProvider.notifier).showToast('Commit 失败：$e',
          tone: ToastTone.error);
    }
  }

  Future<void> _pushBranch() async {
    final port = _resolvePort();
    if (port == null || _pushing) return;
    setState(() => _pushing = true);
    try {
      final res = await port.push(
        cwd: _cwd,
        branch: _status.branch.isNotEmpty ? _status.branch : null,
        setUpstream: _status.upstream.isEmpty,
      );
      if (!mounted) return;
      setState(() => _pushing = false);
      ref.read(appProvider.notifier).showToast('Push 成功：$res',
          tone: ToastTone.ok);
      await _loadAll(silent: true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _pushing = false);
      ref.read(appProvider.notifier).showToast('Push 失败：$e',
          tone: ToastTone.error);
    }
  }

  Future<void> _openBranchSwitcherSheet() async {
    final port = _resolvePort();
    if (port == null) return;
    final newBranchCtrl = TextEditingController();
    var busy = false;

    await showGrassBagSheet<void>(
      context,
      title: '切换或新建分支',
      subtitle: '当前分支：${_status.branch}',
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        return StatefulBuilder(
          builder: (ctx, setSheetState) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: GrassBagTextField(
                      controller: newBranchCtrl,
                      insideGlass: true,
                      monospace: true,
                      placeholder: '新建分支名，如 feat/review-ui',
                      fontSize: 13,
                    ),
                  ),
                  const SizedBox(width: 8),
                  GrassBagPrimaryGlassButton(
                    label: '新建切换',
                    height: 38,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tier: tier,
                    insideGlass: true,
                    enabled: !busy,
                    onTap: () async {
                      final name = newBranchCtrl.text.trim();
                      if (name.isEmpty) return;
                      setSheetState(() => busy = true);
                      try {
                        await port.switchBranch(
                          cwd: _cwd,
                          branch: name,
                          create: true,
                        );
                        if (!sheetCtx.mounted) return;
                        Navigator.of(sheetCtx).pop();
                        if (mounted) {
                          ref.read(appProvider.notifier).showToast(
                                '已创建并切换到 $name',
                                tone: ToastTone.ok,
                              );
                          unawaited(_loadAll(silent: true));
                        }
                      } catch (e) {
                        if (!sheetCtx.mounted) return;
                        setSheetState(() => busy = false);
                        ref
                            .read(appProvider.notifier)
                            .showToast('切换分支失败：$e', tone: ToastTone.error);
                      }
                    },
                  ),
                ],
              ),
              const SizedBox(height: 12),
              for (final b in _branches) ...[
                GrassBagSpringTap(
                  enabled: !busy && !b.isCurrent,
                  onTap: () {
                    unawaited(() async {
                      setSheetState(() => busy = true);
                      try {
                        await port.switchBranch(cwd: _cwd, branch: b.name);
                        if (!sheetCtx.mounted) return;
                        Navigator.of(sheetCtx).pop();
                        if (mounted) {
                          ref.read(appProvider.notifier).showToast(
                                '已切换分支至 ${b.name}',
                                tone: ToastTone.ok,
                              );
                          unawaited(_loadAll(silent: true));
                        }
                      } catch (e) {
                        if (!sheetCtx.mounted) return;
                        setSheetState(() => busy = false);
                        ref
                            .read(appProvider.notifier)
                            .showToast('切换失败：$e', tone: ToastTone.error);
                      }
                    }());
                  },
                  child: Container(
                    margin: const EdgeInsets.only(bottom: 7),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: b.isCurrent ? t.primarySoft : t.fill1,
                      borderRadius: BorderRadius.circular(13),
                    ),
                    child: Row(
                      children: [
                        Icon(
                          CupertinoIcons.arrow_branch,
                          size: 14,
                          color: b.isCurrent ? t.primary : t.text3,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                b.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: 'monospace',
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: b.isCurrent ? t.primary : t.text,
                                ),
                              ),
                              if (b.lastCommitSubject.isNotEmpty)
                                Text(
                                  b.lastCommitSubject,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style:
                                      TextStyle(fontSize: 11.2, color: t.text3),
                                ),
                            ],
                          ),
                        ),
                        if (b.isCurrent)
                          const GrassBagFeatureStatusPill(
                            label: '当前',
                            tone: GrassBagFeatureStatusTone.primary,
                            compact: true,
                          ),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
    newBranchCtrl.dispose();
  }

  Future<void> _openWorktreesSheet() async {
    final port = _resolvePort();
    if (port == null) return;
    final pathCtrl = TextEditingController();
    final branchCtrl = TextEditingController();
    var busy = false;

    await showGrassBagSheet<void>(
      context,
      title: 'Git Worktrees 工作树',
      subtitle: '多分支并行隔离工作目录管理',
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        return StatefulBuilder(
          builder: (ctx, setSheetState) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final wt in _worktrees) ...[
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.all(11),
                  decoration: BoxDecoration(
                    color: wt.isCurrent ? t.primarySoft : t.fill1,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              wt.branch.isNotEmpty ? wt.branch : '(detached)',
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 13,
                                fontWeight: FontWeight.w700,
                                color: wt.isCurrent ? t.primary : t.text,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              wt.path,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11,
                                color: t.text3,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (!wt.isCurrent)
                        GrassBagSecondaryGlassButton(
                          label: '切换',
                          height: 30,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          tier: tier,
                          insideGlass: true,
                          onTap: () {
                            Navigator.of(sheetCtx).pop();
                            setState(() {
                              _cwd = wt.path;
                              _diffCache.clear();
                            });
                            unawaited(_loadAll());
                          },
                        ),
                      if (!wt.isMain && !wt.isCurrent) ...[
                        const SizedBox(width: 6),
                        GrassBagSecondaryGlassButton(
                          label: '移除',
                          height: 30,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          tier: tier,
                          insideGlass: true,
                          enabled: !busy,
                          onTap: () async {
                            setSheetState(() => busy = true);
                            try {
                              await port.removeWorktree(
                                cwd: _cwd,
                                path: wt.path,
                              );
                              if (!sheetCtx.mounted) return;
                              Navigator.of(sheetCtx).pop();
                              unawaited(_loadAll(silent: true));
                            } catch (e) {
                              if (!sheetCtx.mounted) return;
                              setSheetState(() => busy = false);
                              ref
                                  .read(appProvider.notifier)
                                  .showToast('移除失败：$e', tone: ToastTone.error);
                            }
                          },
                        ),
                      ],
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Text(
                '新增 Worktree',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: t.text2,
                ),
              ),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: pathCtrl,
                insideGlass: true,
                monospace: true,
                placeholder: '目录路径（如 ../worktree-review）',
                fontSize: 12.5,
              ),
              const SizedBox(height: 8),
              GrassBagTextField(
                controller: branchCtrl,
                insideGlass: true,
                monospace: true,
                placeholder: '分支名（可选）',
                fontSize: 12.5,
              ),
              const SizedBox(height: 12),
              GrassBagPrimaryGlassButton(
                label: busy ? '创建中…' : '添加 Worktree',
                icon: CupertinoIcons.add,
                tier: tier,
                insideGlass: true,
                enabled: !busy,
                onTap: () async {
                  final p = pathCtrl.text.trim();
                  if (p.isEmpty) return;
                  setSheetState(() => busy = true);
                  try {
                    await port.addWorktree(
                      cwd: _cwd,
                      path: p,
                      branch: branchCtrl.text.trim().isNotEmpty
                          ? branchCtrl.text.trim()
                          : null,
                    );
                    if (!sheetCtx.mounted) return;
                    Navigator.of(sheetCtx).pop();
                    if (mounted) {
                      ref.read(appProvider.notifier).showToast('已添加 Worktree',
                          tone: ToastTone.ok);
                      unawaited(_loadAll(silent: true));
                    }
                  } catch (e) {
                    if (!sheetCtx.mounted) return;
                    setSheetState(() => busy = false);
                    ref
                        .read(appProvider.notifier)
                        .showToast('添加失败：$e', tone: ToastTone.error);
                  }
                },
              ),
            ],
          ),
        );
      },
    );

    pathCtrl.dispose();
    branchCtrl.dispose();
  }

  Future<void> _openCreatePrSheet() async {
    final port = _resolvePort();
    if (port == null) return;
    final titleCtrl = TextEditingController(
      text: _shipInfo.suggestedTitle.isNotEmpty
          ? _shipInfo.suggestedTitle
          : (_commitMsgCtrl.text.trim().isNotEmpty
              ? _commitMsgCtrl.text.trim()
              : 'feat: ${_status.branch}'),
    );
    final bodyCtrl = TextEditingController(text: _shipInfo.suggestedBody);
    var selectedBase = _shipInfo.baseBranch.isNotEmpty
        ? _shipInfo.baseBranch
        : _baseBranches.first;
    var draft = false;
    var submitting = false;

    await showGrassBagSheet<void>(
      context,
      title: '创建 GitHub Pull Request',
      subtitle: '${_status.branch} → $selectedBase',
      bodyBuilder: (sheetCtx) {
        final t = GrassBagTokens.of(sheetCtx);
        final tier = ref.read(appProvider).glassTier;
        return StatefulBuilder(
          builder: (ctx, setSheetState) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('目标基线分支',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: t.text2)),
              const SizedBox(height: 6),
              Wrap(
                spacing: 7,
                runSpacing: 7,
                children: [
                  for (final b in _baseBranches)
                    GrassBagFilterChip(
                      label: b,
                      selected: selectedBase == b,
                      onTap: () => setSheetState(() => selectedBase = b),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              Text('PR 标题',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: titleCtrl,
                insideGlass: true,
                placeholder: '输入 Pull Request 标题',
                fontSize: 13.5,
              ),
              const SizedBox(height: 10),
              Text('变更说明',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: t.text2)),
              const SizedBox(height: 6),
              GrassBagTextField(
                controller: bodyCtrl,
                insideGlass: true,
                maxLines: 5,
                minLines: 3,
                placeholder: '概述本次修改要点与验证结果…',
                fontSize: 13,
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '创建为草稿（Draft PR）',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: t.text,
                      ),
                    ),
                  ),
                  GrassBagGlassSwitch(
                    value: draft,
                    tier: tier,
                    activeColor: t.primary,
                    onChanged: (v) => setSheetState(() => draft = v),
                  ),
                ],
              ),
              const SizedBox(height: 14),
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
                  const SizedBox(width: 10),
                  Expanded(
                    child: GrassBagPrimaryGlassButton(
                      label: submitting ? '创建中…' : '创建 PR',
                      icon: CupertinoIcons.arrow_merge,
                      tier: tier,
                      insideGlass: true,
                      enabled: !submitting,
                      onTap: () async {
                        final title = titleCtrl.text.trim();
                        if (title.isEmpty) return;
                        setSheetState(() => submitting = true);
                        try {
                          final pr = await port.createPullRequest(
                            cwd: _cwd,
                            title: title,
                            body: bodyCtrl.text.trim(),
                            baseBranch: selectedBase,
                            draft: draft,
                          );
                          if (!sheetCtx.mounted) return;
                          Navigator.of(sheetCtx).pop();
                          if (mounted) {
                            setState(() => _activePr = pr);
                            ref.read(appProvider.notifier).showToast(
                                  '已创建 PR #${pr.number}',
                                  tone: ToastTone.ok,
                                );
                          }
                        } catch (e) {
                          if (!sheetCtx.mounted) return;
                          setSheetState(() => submitting = false);
                          ref
                              .read(appProvider.notifier)
                              .showToast('创建 PR 失败：$e', tone: ToastTone.error);
                        }
                      },
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    );

    titleCtrl.dispose();
    bodyCtrl.dispose();
  }

  Future<void> _openExternalUrl(String rawUrl) async {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null) return;
    if (widget.onLaunchExternalUrl != null) {
      await widget.onLaunchExternalUrl!(uri);
    } else {
      await GrassBagNativeBridge.instance.openExternalUrl(uri.toString());
    }
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final slice = ref.watch(
      appProvider.select(
        (s) => (
          glassTier: s.glassTier,
          gitCap: s.kernel.capabilities.gitReviewWorkbench,
        ),
      ),
    );
    final t = GrassBagTokens.of(context);
    final metrics = GbViewportMetrics.of(context);
    final topPad = metrics.effectiveTopInset;
    final botPad = metrics.bottomSafeInset;
    final isWide = MediaQuery.sizeOf(context).width >= 760;
    final port = _resolvePort();
    final canUse = widget.gitReviewPortOverride != null || slice.gitCap;

    final stagedFiles =
        _files.where((f) => f.staged).toList(growable: false);
    final unstagedFiles =
        _files.where((f) => !f.staged).toList(growable: false);

    return GrassBagGlassPage(
      child: Scaffold(
        backgroundColor: Colors.transparent,
        body: GrassBagScrollProgressHost(
          builder: (context, scrollProgress) => Stack(
            children: [
              Positioned.fill(
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: isWide ? 840 : double.infinity,
                    ),
                    child: RefreshIndicator.adaptive(
                      edgeOffset: topPad + 74,
                      onRefresh: () => _loadAll(silent: true),
                      child: CustomScrollView(
                        physics: const BouncingScrollPhysics(
                          parent: AlwaysScrollableScrollPhysics(),
                        ),
                        slivers: [
                          SliverPadding(
                            padding: EdgeInsets.fromLTRB(
                              16,
                              topPad + 76,
                              16,
                              36 + botPad,
                            ),
                            sliver: SliverToBoxAdapter(
                              child: !canUse
                                  ? GrassBagFeatureEmptyCard(
                                      icon: CupertinoIcons.arrow_branch,
                                      title: '当前内核未开放 Git Review 工作台',
                                      subtitle: '连接支持远程 Git Diff、暂存与 PR 流水线的主机后即可启用。',
                                      tier: slice.glassTier,
                                    )
                                  : _loading
                                      ? const Padding(
                                          padding: EdgeInsets.symmetric(
                                            vertical: 54,
                                          ),
                                          child: Center(
                                            child: GrassBagActivityIndicator(
                                              radius: 13,
                                            ),
                                          ),
                                        )
                                      : port == null
                                          ? GrassBagFeatureEmptyCard(
                                              icon: CupertinoIcons
                                                  .wifi_exclamationmark,
                                              title: '尚未连接到远程主机',
                                              subtitle:
                                                  '连接在线主机后即可审查红绿 Diff、提交代码并创建 GitHub PR。',
                                              tier: slice.glassTier,
                                            )
                                          : Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.stretch,
                                              children: [
                                                if (_loadError != null) ...[
                                                  GrassBagStatusBanner(
                                                    tone: GrassBagBannerTone
                                                        .error,
                                                    icon: CupertinoIcons
                                                        .exclamationmark_triangle_fill,
                                                    title: '加载 Git 状态失败',
                                                    message: _loadError!,
                                                    borderRadius: 16,
                                                  ),
                                                  const SizedBox(height: 12),
                                                ],
                                                _buildTopRepoBar(
                                                  t,
                                                  slice.glassTier,
                                                ),
                                                if (_activePr != null) ...[
                                                  const SizedBox(height: 10),
                                                  _buildPrCard(
                                                    t,
                                                    slice.glassTier,
                                                  ),
                                                ],
                                                if (_linearIssue != null) ...[
                                                  const SizedBox(height: 10),
                                                  _buildLinearIssueCard(
                                                    _linearIssue!,
                                                    t,
                                                  ),
                                                ],
                                                const SizedBox(height: 12),
                                                _buildFileSection(
                                                  title:
                                                      '已暂存 Staged (${stagedFiles.length})',
                                                  files: stagedFiles,
                                                  stagedSection: true,
                                                  t: t,
                                                  tier: slice.glassTier,
                                                ),
                                                const SizedBox(height: 12),
                                                _buildFileSection(
                                                  title:
                                                      '未暂存 Unstaged (${unstagedFiles.length})',
                                                  files: unstagedFiles,
                                                  stagedSection: false,
                                                  t: t,
                                                  tier: slice.glassTier,
                                                ),
                                                const SizedBox(height: 14),
                                                _buildShippingAndPrCard(
                                                  t,
                                                  slice.glassTier,
                                                  stagedCount:
                                                      stagedFiles.length,
                                                  includePrCard:
                                                      _activePr == null,
                                                ),
                                              ],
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
                  title: 'Git Review & PR',
                  subtitle: _status.branch.isNotEmpty
                      ? '${_status.repoName} · ${_status.branch}'
                      : '口袋代码审阅与发布工作台',
                  tier: slice.glassTier,
                  scrollProgressListenable: scrollProgress,
                  onBack: () => Navigator.of(context).maybePop(),
                  trailing: GrassBagGlassCircleButton(
                    icon: CupertinoIcons.refresh,
                    tooltip: '刷新 Git 状态',
                    tier: slice.glassTier,
                    useOwnLayer: false,
                    onTap: () => unawaited(_loadAll()),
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

  Widget _buildTopRepoBar(GrassBagTokens t, GrassBagGlassTier tier) {
    final syncLabel = [
      if (_status.ahead > 0) '↑${_status.ahead}',
      if (_status.behind > 0) '↓${_status.behind}',
    ].join(' ');

    return GrassBagCard(
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              GrassBagFrostedIconBadge(
                icon: CupertinoIcons.arrow_branch,
                accent: t.primary,
                size: 36,
                borderRadius: 11,
                iconSize: 17,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _status.repoName.isNotEmpty ? _status.repoName : '工作区仓库',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: t.text,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _status.cwd.isNotEmpty ? _status.cwd : _cwd,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11.2,
                        color: t.text3,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              GrassBagFeatureStatusPill(
                label: _ghAuth.authenticated
                    ? 'GH @${_ghAuth.username.isNotEmpty ? _ghAuth.username : '已认证'}'
                    : 'GitHub 未认证',
                tone: _ghAuth.authenticated
                    ? GrassBagFeatureStatusTone.success
                    : GrassBagFeatureStatusTone.warning,
                icon: _ghAuth.authenticated
                    ? CupertinoIcons.checkmark_shield_fill
                    : CupertinoIcons.lock_slash_fill,
                compact: true,
              ),
            ],
          ),
          const SizedBox(height: 11),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              GrassBagSpringTap(
                onTap: () => unawaited(_openBranchSwitcherSheet()),
                child: GrassBagFeatureStatusPill(
                  label: syncLabel.isNotEmpty
                      ? '${_status.branch} · $syncLabel'
                      : _status.branch,
                  tone: GrassBagFeatureStatusTone.primary,
                  icon: CupertinoIcons.arrow_branch,
                ),
              ),
              GrassBagSpringTap(
                onTap: () => unawaited(_openWorktreesSheet()),
                child: GrassBagFeatureStatusPill(
                  label: 'Worktrees (${_worktrees.isEmpty ? 1 : _worktrees.length})',
                  tone: GrassBagFeatureStatusTone.neutral,
                  icon: CupertinoIcons.folder_badge_plus,
                ),
              ),
              GrassBagFeatureStatusPill(
                label: '${_files.length} 个变更文件',
                tone: _files.isEmpty
                    ? GrassBagFeatureStatusTone.success
                    : GrassBagFeatureStatusTone.warning,
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildLinearIssueCard(
    KernelLinearIssuePreview issue,
    GrassBagTokens t,
  ) {
    return GrassBagFresnelGlassSurface(
      borderRadius: 18,
      elevated: false,
      paintTopSheen: false,
      tintColor: t.isDark
          ? t.primary.withValues(alpha: 0.14)
          : Color.lerp(Colors.white, t.primary, 0.07)!.withValues(alpha: 0.90),
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
      child: Row(
        children: [
          GrassBagFeatureStatusPill(
            label: issue.identifier,
            tone: GrassBagFeatureStatusTone.primary,
            compact: true,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  issue.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: t.text,
                  ),
                ),
                if (issue.state.isNotEmpty || issue.assignee.isNotEmpty)
                  Text(
                    [
                      if (issue.state.isNotEmpty) issue.state,
                      if (issue.priority.isNotEmpty) issue.priority,
                      if (issue.assignee.isNotEmpty) issue.assignee,
                    ].join(' · '),
                    style: TextStyle(fontSize: 11, color: t.text3),
                  ),
              ],
            ),
          ),
          if (issue.url.isNotEmpty)
            GrassBagSpringTap(
              onTap: () => unawaited(_openExternalUrl(issue.url)),
              child: Icon(
                CupertinoIcons.arrow_up_right_square,
                size: 16,
                color: t.primary,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildFileSection({
    required String title,
    required List<KernelGitReviewFile> files,
    required bool stagedSection,
    required GrassBagTokens t,
    required GrassBagGlassTier tier,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 7),
          child: Row(
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: t.text2,
                ),
              ),
              const Spacer(),
              if (files.isNotEmpty)
                GrassBagSpringTap(
                  onTap: () async {
                    final port = _resolvePort();
                    if (port == null) return;
                    final paths = files.map((f) => f.path).toList();
                    if (stagedSection) {
                      await port.unstageFiles(cwd: _cwd, paths: paths);
                    } else {
                      await port.stageFiles(cwd: _cwd, paths: paths);
                    }
                    if (!mounted) return;
                    _diffCache.clear();
                    unawaited(_loadAll(silent: true));
                  },
                  child: Text(
                    stagedSection ? '全部取消暂存' : '全部暂存',
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: t.primary,
                    ),
                  ),
                ),
            ],
          ),
        ),
        if (files.isEmpty)
          GrassBagCard(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            child: Text(
              stagedSection ? '暂存区为空，点击下方文件一键 Stage' : '工作树干净，没有未暂存改动',
              style: TextStyle(fontSize: 12.5, color: t.text3),
            ),
          )
        else
          for (final file in files) ...[
            _buildFileCard(file, t, tier),
            const SizedBox(height: 8),
          ],
      ],
    );
  }

  Widget _buildFileCard(
    KernelGitReviewFile file,
    GrassBagTokens t,
    GrassBagGlassTier tier,
  ) {
    final key = _fileDiffKey(file);
    final expanded = _expandedKeys.contains(key);
    final loadingDiff = _loadingDiffKeys.contains(key);
    final diff = _diffCache[key];
    final busy = _busyKeys.contains(key);

    final (badgeColor, badgeTone) = switch (file.status) {
      'A' || 'U' => (t.ok, GrassBagFeatureStatusTone.success),
      'D' => (t.err, GrassBagFeatureStatusTone.danger),
      'R' => (t.warn, GrassBagFeatureStatusTone.warning),
      _ => (t.primary, GrassBagFeatureStatusTone.primary),
    };

    return GrassBagCard(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              GrassBagSpringTap(
                onTap: () => unawaited(_toggleExpandFile(file)),
                child: Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: Icon(
                    expanded
                        ? CupertinoIcons.chevron_down
                        : CupertinoIcons.chevron_right,
                    size: 14,
                    color: t.text3,
                  ),
                ),
              ),
              GrassBagFeatureStatusPill(
                label: file.status,
                tone: badgeTone,
                compact: true,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: GrassBagSpringTap(
                  onTap: () => unawaited(_toggleExpandFile(file)),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        file.path,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: t.text,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Text(
                            '+${file.added}',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: t.ok,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            '-${file.removed}',
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: t.err,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 6),
              GrassBagSecondaryGlassButton(
                label: file.staged ? 'Unstage' : 'Stage',
                height: 28,
                padding: const EdgeInsets.symmetric(horizontal: 9),
                tier: tier,
                insideGlass: true,
                enabled: !busy,
                onTap: () => unawaited(_stageOrUnstage(file)),
              ),
              if (!file.staged) ...[
                const SizedBox(width: 6),
                GrassBagGlassCircleButton(
                  icon: CupertinoIcons.arrow_uturn_left,
                  tooltip: 'Revert 撤销改动',
                  size: 28,
                  tier: tier,
                  useOwnLayer: false,
                  onTap: () => unawaited(_revertFile(file)),
                ),
              ],
            ],
          ),
          if (expanded) ...[
            const SizedBox(height: 10),
            if (loadingDiff)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 14),
                child: Center(child: GrassBagActivityIndicator(radius: 10)),
              )
            else if (diff != null && diff.diffText.isNotEmpty)
              _buildLineNumberedDiffView(diff.diffText, t, badgeColor)
            else
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: t.fill1,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  '无可展示的文本 Diff 内容',
                  style: TextStyle(fontSize: 11.5, color: t.text3),
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildLineNumberedDiffView(
    String diffText,
    GrassBagTokens t,
    Color accent,
  ) {
    final lines = diffText.split('\n');
    var oldLine = 0;
    var newLine = 0;
    final hunkRe = RegExp(r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@');

    return Container(
      decoration: BoxDecoration(
        color: t.isDark
            ? const Color(0xFF0D1117)
            : const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: t.sep),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final rawLine in lines.take(80))
            () {
              final hunk = hunkRe.firstMatch(rawLine);
              if (hunk != null) {
                oldLine = int.tryParse(hunk.group(1) ?? '') ?? 1;
                newLine = int.tryParse(hunk.group(2) ?? '') ?? 1;
                return Container(
                  color: t.primarySoft.withValues(alpha: t.isDark ? 0.24 : 0.65),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  child: Text(
                    rawLine,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 10.8,
                      fontWeight: FontWeight.w600,
                      color: t.primary,
                    ),
                  ),
                );
              }
              final isMeta = rawLine.startsWith('diff --git') ||
                  rawLine.startsWith('index ') ||
                  rawLine.startsWith('--- ') ||
                  rawLine.startsWith('+++ ');
              if (isMeta) {
                return Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 1.5,
                  ),
                  child: Text(
                    rawLine,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 10.5,
                      color: t.text3,
                    ),
                  ),
                );
              }
              final isAdd = rawLine.startsWith('+');
              final isDel = rawLine.startsWith('-');
              final lineNoStr = isAdd
                  ? '${newLine++}'
                  : (isDel
                      ? '${oldLine++}'
                      : (oldLine > 0
                          ? '${newLine++}'
                          : ''));
              if (!isAdd && !isDel && oldLine > 0) {
                oldLine++;
              }
              final rowBg = isAdd
                  ? t.ok.withValues(alpha: t.isDark ? 0.16 : 0.12)
                  : (isDel
                      ? t.err.withValues(alpha: t.isDark ? 0.18 : 0.11)
                      : Colors.transparent);
              final fg = isAdd
                  ? (t.isDark ? const Color(0xFF86EFAC) : const Color(0xFF166534))
                  : (isDel
                      ? (t.isDark
                          ? const Color(0xFFFCA5A5)
                          : const Color(0xFF991B1B))
                      : t.text2);

              return Container(
                color: rowBg,
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 28,
                      child: Text(
                        lineNoStr,
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 10.2,
                          color: t.text3,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        rawLine,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 11.2,
                          height: 1.35,
                          color: fg,
                        ),
                      ),
                    ),
                  ],
                ),
              );
            }(),
        ],
      ),
    );
  }

  Widget _buildShippingAndPrCard(
    GrassBagTokens t,
    GrassBagGlassTier tier, {
    required int stagedCount,
    bool includePrCard = true,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Commit & Push Glass Card
        GrassBagCard(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text(
                    '提交与推送（Ship）',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: t.text,
                    ),
                  ),
                  const Spacer(),
                  GrassBagFeatureStatusPill(
                    label: stagedCount > 0 ? '$stagedCount 个已暂存' : '等待暂存',
                    tone: stagedCount > 0
                        ? GrassBagFeatureStatusTone.success
                        : GrassBagFeatureStatusTone.neutral,
                    compact: true,
                  ),
                ],
              ),
              const SizedBox(height: 10),
              GrassBagTextField(
                controller: _commitMsgCtrl,
                insideGlass: true,
                maxLines: 2,
                minLines: 1,
                placeholder: '输入 Commit 提交信息（例如 feat: 完成评审工作台）',
                fontSize: 13,
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: GrassBagPrimaryGlassButton(
                      label: _committing ? '提交中…' : 'Commit',
                      icon: CupertinoIcons.checkmark_alt_circle_fill,
                      height: 38,
                      tier: tier,
                      insideGlass: true,
                      enabled: !_committing,
                      onTap: () => unawaited(_commitChanges()),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: GrassBagSecondaryGlassButton(
                      label: _pushing
                          ? '推送中…'
                          : (_status.ahead > 0
                              ? 'Push ↑${_status.ahead}'
                              : 'Push'),
                      icon: CupertinoIcons.cloud_upload_fill,
                      height: 38,
                      tier: tier,
                      insideGlass: true,
                      enabled: !_pushing,
                      onTap: () => unawaited(_pushBranch()),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        if (includePrCard) ...[
          const SizedBox(height: 12),
          _buildPrCard(t, tier),
        ],
      ],
    );
  }

  Widget _buildPrCard(GrassBagTokens t, GrassBagGlassTier tier) {
    return GrassBagCard(
      padding: const EdgeInsets.all(14),
      child: _activePr != null
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    GrassBagFrostedIconBadge(
                      icon: CupertinoIcons.arrow_merge,
                      accent: _activePr!.state == 'MERGED' ? t.dusk : t.ok,
                      size: 34,
                      borderRadius: 10,
                      iconSize: 16,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '#${_activePr!.number} ${_activePr!.title}',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w700,
                              color: t.text,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${_activePr!.headBranch.isNotEmpty ? _activePr!.headBranch : _status.branch} → ${_activePr!.baseBranch}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11,
                              color: t.text3,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    GrassBagFeatureStatusPill(
                      label: _activePr!.state,
                      tone: _activePr!.state == 'OPEN'
                          ? GrassBagFeatureStatusTone.success
                          : GrassBagFeatureStatusTone.primary,
                      compact: true,
                    ),
                  ],
                ),
                if (_activePr!.checksSummary.isNotEmpty) ...[
                  const SizedBox(height: 7),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '检查：${_activePr!.checksSummary}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 11.8, color: t.text2),
                        ),
                      ),
                      if (_activePr!.url.isNotEmpty)
                        GrassBagSecondaryGlassButton(
                          label: '在 GitHub 打开 PR',
                          icon: CupertinoIcons.arrow_up_right_square,
                          height: 30,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                          tier: tier,
                          insideGlass: true,
                          onTap: () => unawaited(_openExternalUrl(_activePr!.url)),
                        ),
                    ],
                  ),
                ] else if (_activePr!.url.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  GrassBagSecondaryGlassButton(
                    label: '在 GitHub 打开 PR',
                    icon: CupertinoIcons.arrow_up_right_square,
                    height: 34,
                    tier: tier,
                    insideGlass: true,
                    onTap: () => unawaited(_openExternalUrl(_activePr!.url)),
                  ),
                ],
              ],
            )
          : Row(
              children: [
                GrassBagFrostedIconBadge(
                  icon: CupertinoIcons.arrow_merge,
                  accent: t.primary,
                  size: 36,
                  borderRadius: 11,
                  iconSize: 17,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'GitHub Pull Request',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: t.text,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '当前分支尚无已关联 PR，目标基线 ${_shipInfo.baseBranch}',
                        style: TextStyle(fontSize: 11.8, color: t.text3),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                GrassBagPrimaryGlassButton(
                  label: '创建 PR',
                  icon: CupertinoIcons.add,
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  tier: tier,
                  insideGlass: true,
                  onTap: () => unawaited(_openCreatePrSheet()),
                ),
              ],
            ),
    );
  }
}
