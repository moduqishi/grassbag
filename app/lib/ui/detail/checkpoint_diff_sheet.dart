import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart'
    show Colors, Material, MaterialType, SelectionArea, SelectionContainer;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityData;

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_ios27_primitives.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/mini_app_theme.dart' show MiniAppSurfaceStyle;
import '../common/preview_highlight_utils.dart';

/// Immutable summary metadata describing a workspace shadow checkpoint.
@immutable
class CheckpointSummary {
  const CheckpointSummary({
    required this.id,
    required this.label,
    this.branch = '',
    this.createdAtMs = 0,
    this.treeSha = '',
  });

  factory CheckpointSummary.fromMap(Map<String, dynamic> raw) {
    final id = raw['id']?.toString().trim() ?? '';
    final label = raw['label']?.toString().trim() ?? '';
    return CheckpointSummary(
      id: id,
      label: label.isNotEmpty ? label : (id.isNotEmpty ? id : '未命名快照'),
      branch: raw['branch']?.toString().trim() ?? '',
      createdAtMs: (raw['createdAt'] as num?)?.toInt() ?? 0,
      treeSha: raw['treeSha']?.toString().trim() ?? '',
    );
  }

  final String id;
  final String label;
  final String branch;
  final int createdAtMs;
  final String treeSha;

  String get shortSha {
    final clean = treeSha.trim();
    if (clean.length <= 7) return clean;
    return clean.substring(0, 7);
  }

  String get formattedTime {
    if (createdAtMs <= 0) return '';
    final dt = DateTime.fromMillisecondsSinceEpoch(createdAtMs);
    final mm = dt.month.toString().padLeft(2, '0');
    final dd = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final min = dt.minute.toString().padLeft(2, '0');
    return '$mm/$dd $hh:$min';
  }
}

/// Resolved workspace scope for checkpoint diff preview & partial rollback.
@immutable
class CheckpointDiffScope {
  const CheckpointDiffScope({
    required this.scopeId,
    required this.sessionId,
    required this.isTemporary,
    required this.scopeSignature,
  });

  final String scopeId;
  final String? sessionId;
  final bool isTemporary;
  final String scopeSignature;
}

/// Capability and connectivity availability states for checkpoint diff preview.
enum CheckpointDiffAvailability {
  ready,
  kernelUnsupported,
  temporaryChatUnsupported,
  directModeUnsupported,
  offline,
  hostCapabilityUnsupported,
  noWorkspace,
}

/// Result returned when executing a full or partial checkpoint rollback.
@immutable
class CheckpointRestoreOutcome {
  const CheckpointRestoreOutcome({
    required this.restored,
    this.partial = false,
    this.restoredPaths = const <String>[],
    this.backupCheckpointId,
    this.errorMessage,
  });

  final bool restored;
  final bool partial;
  final List<String> restoredPaths;
  final String? backupCheckpointId;
  final String? errorMessage;
}

/// Signature for loading a read-only checkpoint diff against the workspace.
typedef CheckpointDiffLoader = Future<WorkspaceCheckpointDiffResult> Function({
  required String workspaceId,
  required String checkpointId,
  String? sessionId,
  required Future<void> cancelSignal,
});

/// Signature for executing a full or partial checkpoint restore.
typedef CheckpointRestoreExecutor = Future<CheckpointRestoreOutcome> Function({
  required String workspaceId,
  required String checkpointId,
  List<String>? paths,
  required bool createBackupBeforeRestore,
  String? sessionId,
});

/// Aggregate selection statistics for the active checkpoint diff file list.
@immutable
class CheckpointSelectionStats {
  const CheckpointSelectionStats({
    required this.totalFiles,
    required this.selectedFiles,
    required this.selectedAdditions,
    required this.selectedDeletions,
    required this.totalAdditions,
    required this.totalDeletions,
  });

  final int totalFiles;
  final int selectedFiles;
  final int selectedAdditions;
  final int selectedDeletions;
  final int totalAdditions;
  final int totalDeletions;

  bool get allSelected => totalFiles > 0 && selectedFiles == totalFiles;
  bool get noneSelected => selectedFiles == 0;
  bool get isPartialSelection => selectedFiles > 0 && selectedFiles < totalFiles;
}

/// Computes selected/total file and line change statistics deterministically.
CheckpointSelectionStats computeCheckpointSelectionStats(
  List<WorkspaceCheckpointDiffFile> files,
  Set<String> selectedPaths,
) {
  var selectedFiles = 0;
  var selectedAdd = 0;
  var selectedDel = 0;
  var totalAdd = 0;
  var totalDel = 0;
  for (final file in files) {
    totalAdd += file.additions;
    totalDel += file.deletions;
    if (selectedPaths.contains(file.path)) {
      selectedFiles++;
      selectedAdd += file.additions;
      selectedDel += file.deletions;
    }
  }
  return CheckpointSelectionStats(
    totalFiles: files.length,
    selectedFiles: selectedFiles,
    selectedAdditions: selectedAdd,
    selectedDeletions: selectedDel,
    totalAdditions: totalAdd,
    totalDeletions: totalDel,
  );
}

/// Resolves the active workspace scope for checkpoint operations while strictly
/// isolating temporary chat sessions from persistent workspace scopes.
CheckpointDiffScope resolveCheckpointDiffScope(
  GrassBagAppState state, {
  bool Function(String? sessionId)? isEphemeralSession,
}) {
  final activeSid = state.activeSessionId;
  final isTemp = state.isTemporaryChat ||
      (isEphemeralSession != null && isEphemeralSession(activeSid));
  final sig =
      '${state.activeHostId}|${activeSid ?? ''}|${state.activeWorkspace}|$isTemp|${state.temporaryChatCwd ?? ''}';

  if (isTemp) {
    if (activeSid != null &&
        activeSid.isNotEmpty &&
        !activeSid.startsWith('pending-session-')) {
      return CheckpointDiffScope(
        scopeId: activeSid,
        sessionId: activeSid,
        isTemporary: true,
        scopeSignature: sig,
      );
    }
    return CheckpointDiffScope(
      scopeId: state.temporaryChatCwd?.trim() ?? '',
      sessionId: null,
      isTemporary: true,
      scopeSignature: sig,
    );
  }

  final activeWs = state.activeWorkspaceItem;
  var sessionMatchesWorkspace = false;
  if (activeSid != null &&
      activeSid.isNotEmpty &&
      !activeSid.startsWith('pending-session-')) {
    if (activeWs == null) {
      sessionMatchesWorkspace = true;
    } else {
      final sess = state.sessions.where((s) => s.id == activeSid).firstOrNull;
      if (sess == null) {
        sessionMatchesWorkspace = state.parentSessionId != null ||
            (state.activeChildWorktree != null &&
                state.activeChildWorktree!.isNotEmpty) ||
            state.subagents.any((sub) => sub.id == activeSid);
      } else if (sess.workspaceId != null && sess.workspaceId!.isNotEmpty) {
        sessionMatchesWorkspace = sess.workspaceId == activeWs.id;
      } else if (sess.cwd != null &&
          sess.cwd!.isNotEmpty &&
          activeWs.path.isNotEmpty) {
        final normSess = sess.cwd!.trim().replaceFirst(RegExp(r'/+$'), '');
        final normWs = activeWs.path.trim().replaceFirst(RegExp(r'/+$'), '');
        sessionMatchesWorkspace = normSess == normWs;
      }
    }
  }

  if (sessionMatchesWorkspace && activeSid != null) {
    return CheckpointDiffScope(
      scopeId: activeSid,
      sessionId: activeSid,
      isTemporary: false,
      scopeSignature: sig,
    );
  }

  final wsScope = (activeWs != null && activeWs.path.isNotEmpty)
      ? activeWs.path
      : (activeWs?.id.isNotEmpty == true
          ? activeWs!.id
          : (state.activeWorkspace.trim().isNotEmpty
              ? state.activeWorkspace.trim()
              : (activeSid != null && !activeSid.startsWith('pending-session-')
                  ? activeSid
                  : '')));

  return CheckpointDiffScope(
    scopeId: wsScope,
    sessionId: null,
    isTemporary: false,
    scopeSignature: sig,
  );
}

/// Evaluates whether checkpoint diff preview is supported by the active
/// [AgentKernelPort], live host [Capabilities], session mode, and connection.
CheckpointDiffAvailability resolveCheckpointDiffAvailability(
  GrassBagAppState state, {
  required CheckpointDiffScope scope,
  required bool hasLiveClient,
  required bool isVanillaDirect,
  bool hasCustomLoader = false,
  bool runtimeEndpointUnsupported = false,
}) {
  if (scope.isTemporary || state.isTemporaryChat) {
    return CheckpointDiffAvailability.temporaryChatUnsupported;
  }
  if (!state.kernel.capabilities.workspaceSearch) {
    return CheckpointDiffAvailability.kernelUnsupported;
  }
  if (state.connectionPhase != ConnectionPhase.connected ||
      (!hasLiveClient && !hasCustomLoader)) {
    return CheckpointDiffAvailability.offline;
  }
  if (state.activeHost.directMode || isVanillaDirect) {
    return CheckpointDiffAvailability.directModeUnsupported;
  }
  if (runtimeEndpointUnsupported) {
    return CheckpointDiffAvailability.hostCapabilityUnsupported;
  }
  final liveCaps = state.liveCapabilities;
  if (liveCaps != null) {
    if (liveCaps.domains.containsKey('files') && !liveCaps.hasDomain('files')) {
      return CheckpointDiffAvailability.hostCapabilityUnsupported;
    }
    if (liveCaps.rawCapabilities['checkpointDiff'] == false) {
      return CheckpointDiffAvailability.hostCapabilityUnsupported;
    }
    final filesDomain = liveCaps.domains['files'];
    final advertisedFeatures = filesDomain?.features ?? const <String>[];
    if (advertisedFeatures.isNotEmpty && !liveCaps.supportsCheckpointDiff) {
      return CheckpointDiffAvailability.hostCapabilityUnsupported;
    }
  }
  if (scope.scopeId.isEmpty) {
    return CheckpointDiffAvailability.noWorkspace;
  }
  return CheckpointDiffAvailability.ready;
}

/// Whether the active host supports selective per-file partial rollback.
bool resolveSupportsPartialCheckpointRestore(
  GrassBagAppState state, {
  bool hasCustomExecutor = false,
}) {
  if (hasCustomExecutor) return true;
  final liveCaps = state.liveCapabilities;
  if (liveCaps == null) return true;
  if (liveCaps.rawCapabilities['checkpointPartialRestore'] == false) {
    return false;
  }
  final filesDomain = liveCaps.domains['files'];
  final advertisedFeatures = filesDomain?.features ?? const <String>[];
  if (advertisedFeatures.isNotEmpty) {
    return liveCaps.supportsCheckpointPartialRestore;
  }
  return true;
}

/// Presents the Apple iOS 27 Liquid Glass Checkpoint Partial-Rollback Diff
/// Preview Sheet as a bottom-anchored (mobile) or centered (wide/desktop) modal.
Future<CheckpointRestoreOutcome?> showCheckpointDiffSheet(
  BuildContext context, {
  required CheckpointSummary checkpoint,
  CheckpointDiffLoader? diffLoader,
  CheckpointRestoreExecutor? restoreExecutor,
  WorkspaceCheckpointDiffResult? initialDiff,
  VoidCallback? onRestored,
}) {
  final t = GrassBagTokens.of(context);
  final reduceMotion = GrassBagMotion.reduceMotion(context);
  final scrimColor = t.isDark
      ? Colors.black.withValues(alpha: 0.42)
      : Colors.black.withValues(alpha: 0.18);

  HapticFeedback.selectionClick();
  return showGeneralDialog<CheckpointRestoreOutcome>(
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
          if (reduceMotion)
            FadeTransition(
              opacity: curved,
              child: child,
            )
          else
            SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, 0.12),
                end: Offset.zero,
              ).animate(curved),
              child: child,
            ),
        ],
      );
    },
    pageBuilder: (dialogCtx, _, __) => _CheckpointDiffSheetModalHost(
      checkpoint: checkpoint,
      diffLoader: diffLoader,
      restoreExecutor: restoreExecutor,
      initialDiff: initialDiff,
      onRestored: onRestored,
    ),
  );
}

class _CheckpointDiffSheetModalHost extends StatefulWidget {
  const _CheckpointDiffSheetModalHost({
    required this.checkpoint,
    this.diffLoader,
    this.restoreExecutor,
    this.initialDiff,
    this.onRestored,
  });

  final CheckpointSummary checkpoint;
  final CheckpointDiffLoader? diffLoader;
  final CheckpointRestoreExecutor? restoreExecutor;
  final WorkspaceCheckpointDiffResult? initialDiff;
  final VoidCallback? onRestored;

  @override
  State<_CheckpointDiffSheetModalHost> createState() =>
      _CheckpointDiffSheetModalHostState();
}

class _CheckpointDiffSheetModalHostState
    extends State<_CheckpointDiffSheetModalHost> {
  double _dragOffset = 0.0;
  bool _expanded = false;

  void _onDragUpdate(DragUpdateDetails d) {
    final next = _dragOffset + d.delta.dy;
    setState(() {
      _dragOffset = next < 0 ? (next * 0.32).clamp(-32.0, 0.0) : next;
    });
  }

  void _onDragEnd(DragEndDetails d) {
    final vel = d.primaryVelocity ?? 0.0;
    if (_dragOffset > 76.0 || vel > 540.0) {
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
    final size = MediaQuery.sizeOf(context);
    final viewPad = MediaQuery.viewPaddingOf(context);
    final kbInset = MediaQuery.viewInsetsOf(context).bottom;
    final isWide = size.width >= 680.0;

    final topMargin = viewPad.top + (isWide ? 32.0 : 44.0);
    final bottomMargin = math.max(
      isWide ? 24.0 : (viewPad.bottom > 0 ? viewPad.bottom + 8.0 : 12.0),
      kbInset + 10.0,
    );
    final availableH =
        (size.height - topMargin - bottomMargin).clamp(320.0, size.height);
    final maxSheetH = _expanded
        ? availableH
        : math.min(availableH, isWide ? 680.0 : 728.0);
    final maxSheetW = isWide ? math.min(size.width - 48.0, 920.0) : size.width - 20.0;

    return Focus(
      autofocus: true,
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
        alignment: isWide ? Alignment.center : Alignment.bottomCenter,
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            isWide ? 24.0 : 10.0,
            topMargin,
            isWide ? 24.0 : 10.0,
            bottomMargin,
          ),
          child: Transform.translate(
            offset: Offset(0, _dragOffset),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: maxSheetW,
                maxHeight: maxSheetH,
              ),
              child: CheckpointDiffSheet(
                checkpoint: widget.checkpoint,
                diffLoader: widget.diffLoader,
                restoreExecutor: widget.restoreExecutor,
                initialDiff: widget.initialDiff,
                showDragHandle: !isWide,
                onHeaderDragUpdate: isWide ? null : _onDragUpdate,
                onHeaderDragEnd: isWide ? null : _onDragEnd,
                onHeaderDoubleTap: () {
                  GrassBagHaptics.selection();
                  setState(() => _expanded = !_expanded);
                },
                onClose: (outcome) => Navigator.of(context).maybePop(outcome),
                onRestored: widget.onRestored,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Apple iOS 27 Liquid Glass panel for inspecting per-file Unified Diffs between
/// a historical workspace checkpoint and the live working tree, selecting a
/// subset of files to roll back, and creating an automatic safety backup first.
class CheckpointDiffSheet extends ConsumerStatefulWidget {
  const CheckpointDiffSheet({
    super.key,
    required this.checkpoint,
    this.diffLoader,
    this.restoreExecutor,
    this.initialDiff,
    this.showDragHandle = true,
    this.onHeaderDragUpdate,
    this.onHeaderDragEnd,
    this.onHeaderDoubleTap,
    this.onClose,
    this.onRestored,
  });

  final CheckpointSummary checkpoint;
  final CheckpointDiffLoader? diffLoader;
  final CheckpointRestoreExecutor? restoreExecutor;
  final WorkspaceCheckpointDiffResult? initialDiff;
  final bool showDragHandle;
  final GestureDragUpdateCallback? onHeaderDragUpdate;
  final GestureDragEndCallback? onHeaderDragEnd;
  final VoidCallback? onHeaderDoubleTap;
  final void Function(CheckpointRestoreOutcome? outcome)? onClose;
  final VoidCallback? onRestored;

  @override
  ConsumerState<CheckpointDiffSheet> createState() => _CheckpointDiffSheetState();
}

class _CheckpointDiffSheetState extends ConsumerState<CheckpointDiffSheet> {
  WorkspaceCheckpointDiffResult? _diffResult;
  bool _loading = false;
  bool _restoring = false;
  bool _createBackupBeforeRestore = true;
  bool _runtimeEndpointUnsupported = false;
  String? _loadError;
  String? _restoreError;
  final Set<String> _selectedPaths = <String>{};
  String? _activePreviewPath;
  Completer<void>? _activeCancelCompleter;
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    if (widget.initialDiff != null) {
      _applyLoadedDiff(widget.initialDiff!);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_loadDiff());
        }
      });
    }
  }

  @override
  void didUpdateWidget(covariant CheckpointDiffSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.checkpoint.id != widget.checkpoint.id) {
      if (widget.initialDiff != null) {
        _applyLoadedDiff(widget.initialDiff!);
      } else {
        unawaited(_loadDiff());
      }
    }
  }

  @override
  void dispose() {
    _cancelInFlightLoad();
    super.dispose();
  }

  void _cancelInFlightLoad() {
    final c = _activeCancelCompleter;
    if (c != null && !c.isCompleted) {
      c.complete();
    }
    _activeCancelCompleter = null;
  }

  void _applyLoadedDiff(WorkspaceCheckpointDiffResult result) {
    _diffResult = result;
    _loadError = null;
    _restoreError = null;
    _selectedPaths
      ..clear()
      ..addAll(result.files.map((f) => f.path));
    _activePreviewPath = result.files.isNotEmpty ? result.files.first.path : null;
  }

  CheckpointDiffScope _currentScope(GrassBagAppState state) {
    final ctrl = ref.read(appProvider.notifier);
    return resolveCheckpointDiffScope(
      state,
      isEphemeralSession: ctrl.isEphemeralSessionId,
    );
  }

  CheckpointDiffAvailability _currentAvailability(
    GrassBagAppState state,
    CheckpointDiffScope scope,
  ) {
    final client = ref.read(appProvider.notifier).liveClient;
    return resolveCheckpointDiffAvailability(
      state,
      scope: scope,
      hasLiveClient: client != null,
      isVanillaDirect: client?.isVanillaDirect ?? false,
      hasCustomLoader: widget.diffLoader != null || widget.initialDiff != null,
      runtimeEndpointUnsupported: _runtimeEndpointUnsupported,
    );
  }

  Future<void> _loadDiff() async {
    final state = ref.read(appProvider);
    final scope = _currentScope(state);
    final availability = _currentAvailability(state, scope);
    if (availability != CheckpointDiffAvailability.ready) {
      if (mounted) {
        setState(() {
          _loading = false;
          _loadError = null;
        });
      }
      return;
    }

    _cancelInFlightLoad();
    final cancelCompleter = Completer<void>();
    _activeCancelCompleter = cancelCompleter;
    final seq = ++_loadSeq;

    if (mounted) {
      setState(() {
        _loading = true;
        _loadError = null;
        _restoreError = null;
      });
    }

    try {
      final WorkspaceCheckpointDiffResult loaded;
      if (widget.diffLoader != null) {
        loaded = await widget.diffLoader!(
          workspaceId: scope.scopeId,
          checkpointId: widget.checkpoint.id,
          sessionId: scope.sessionId,
          cancelSignal: cancelCompleter.future,
        );
      } else {
        final client = ref.read(appProvider.notifier).liveClient;
        if (client == null) {
          throw StateError('当前未连接到主机');
        }
        loaded = await client.getWorkspaceCheckpointDiff(
          scope.scopeId,
          widget.checkpoint.id,
          sessionId: scope.sessionId,
          cancelSignal: cancelCompleter.future,
        );
      }

      if (!mounted || seq != _loadSeq || cancelCompleter.isCompleted) return;
      setState(() {
        _applyLoadedDiff(loaded);
        _loading = false;
      });
    } on GbridgeException catch (e) {
      if (!mounted || seq != _loadSeq || cancelCompleter.isCompleted) return;
      final isUnsupported = e.status == 404 && e.code == 'gbridge/not_found' ||
          e.status == 501 ||
          e.code == 'gbridge/endpoint_unsupported';
      setState(() {
        _loading = false;
        if (isUnsupported) {
          _runtimeEndpointUnsupported = true;
          _loadError = null;
        } else {
          _loadError = e.message.trim().isNotEmpty ? e.message.trim() : '加载快照差异失败';
        }
      });
    } catch (e) {
      if (!mounted || seq != _loadSeq || cancelCompleter.isCompleted) return;
      setState(() {
        _loading = false;
        _loadError = e.toString().replaceFirst(RegExp(r'^Exception:\s*'), '');
      });
    }
  }

  void _toggleFileSelection(String path) {
    if (_restoring) return;
    GrassBagHaptics.selection();
    setState(() {
      if (!_selectedPaths.remove(path)) {
        _selectedPaths.add(path);
      }
      _restoreError = null;
    });
  }

  void _toggleSelectAll(List<WorkspaceCheckpointDiffFile> files) {
    if (_restoring || files.isEmpty) return;
    GrassBagHaptics.selection();
    setState(() {
      final allSelected = files.every((f) => _selectedPaths.contains(f.path));
      if (allSelected) {
        _selectedPaths.clear();
      } else {
        _selectedPaths
          ..clear()
          ..addAll(files.map((f) => f.path));
      }
      _restoreError = null;
    });
  }

  void _invertSelection(List<WorkspaceCheckpointDiffFile> files) {
    if (_restoring || files.isEmpty) return;
    GrassBagHaptics.selection();
    setState(() {
      final next = <String>{};
      for (final file in files) {
        if (!_selectedPaths.contains(file.path)) {
          next.add(file.path);
        }
      }
      _selectedPaths
        ..clear()
        ..addAll(next);
      _restoreError = null;
    });
  }

  void _selectPreviewFile(String path) {
    if (_activePreviewPath == path) return;
    GrassBagHaptics.selection();
    setState(() => _activePreviewPath = path);
  }

  Future<void> _executeRollback({bool forceFullRestore = false}) async {
    if (_restoring) return;
    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final scope = _currentScope(state);
    final files = _diffResult?.files ?? const <WorkspaceCheckpointDiffFile>[];
    final canPartial = resolveSupportsPartialCheckpointRestore(
      state,
      hasCustomExecutor: widget.restoreExecutor != null,
    );

    List<String>? pathsToRestore;
    if (!forceFullRestore && canPartial) {
      final orderedSelected = [
        for (final f in files)
          if (_selectedPaths.contains(f.path)) f.path,
      ];
      if (orderedSelected.isEmpty) return;
      // Pass explicit file paths when a subset is selected; if all diff files
      // are selected we still pass them explicitly when partial restore is
      // supported so untracked unrelated files stay untouched unless listed.
      pathsToRestore = orderedSelected;
    }

    GrassBagHaptics.confirm();
    setState(() {
      _restoring = true;
      _restoreError = null;
    });

    try {
      final CheckpointRestoreOutcome outcome;
      if (widget.restoreExecutor != null) {
        outcome = await widget.restoreExecutor!(
          workspaceId: scope.scopeId,
          checkpointId: widget.checkpoint.id,
          paths: pathsToRestore,
          createBackupBeforeRestore: _createBackupBeforeRestore,
          sessionId: scope.sessionId,
        );
      } else {
        final client = ctrl.liveClient;
        if (client == null) {
          throw StateError('当前未连接到主机，无法执行回滚');
        }
        final resp = await client.restoreWorkspaceCheckpoint(
          scope.scopeId,
          checkpointId: widget.checkpoint.id,
          paths: pathsToRestore,
          skipAutoBackup: !_createBackupBeforeRestore,
          sessionId: scope.sessionId,
        );
        final restoredRaw = resp['restoredPaths'];
        final restoredPaths = restoredRaw is List
            ? restoredRaw.map((e) => e.toString()).toList(growable: false)
            : (pathsToRestore ?? const <String>[]);
        outcome = CheckpointRestoreOutcome(
          restored: resp['restored'] != false,
          partial: resp['partial'] == true,
          restoredPaths: restoredPaths,
          backupCheckpointId: resp['backupCheckpointId']?.toString(),
        );
      }

      if (!mounted) return;
      if (!outcome.restored) {
        setState(() {
          _restoring = false;
          _restoreError = outcome.errorMessage?.trim().isNotEmpty == true
              ? outcome.errorMessage!.trim()
              : '回滚未完成，请重试';
        });
        return;
      }

      // Sync workspace diff & directory tree silently after restore.
      if (widget.restoreExecutor == null) {
        unawaited(ctrl.refreshWorkspaceDiffs(silent: true));
        unawaited(
          ctrl.loadWorkspaceDirectory(
            path: state.workspaceCurrentPath.isEmpty
                ? '.'
                : state.workspaceCurrentPath,
            silent: true,
          ),
        );
      }

      final count = pathsToRestore?.length ?? outcome.restoredPaths.length;
      final backupTag = _createBackupBeforeRestore ? '（已先创建保护快照）' : '';
      final toastText = outcome.partial && count > 0
          ? '已局部回滚 $count 个文件$backupTag'
          : '已恢复到快照「${widget.checkpoint.label}」$backupTag';
      ctrl.showToast(toastText, tone: ToastTone.ok);
      widget.onRestored?.call();
      widget.onClose?.call(outcome);
    } on GbridgeException catch (e) {
      if (!mounted) return;
      setState(() {
        _restoring = false;
        _restoreError = e.message.trim().isNotEmpty ? e.message.trim() : '回滚失败';
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _restoring = false;
        _restoreError = e.toString().replaceFirst(RegExp(r'^Exception:\s*'), '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final state = ref.watch(appProvider);
    final scope = _currentScope(state);
    final availability = _currentAvailability(state, scope);
    final canPartial = resolveSupportsPartialCheckpointRestore(
      state,
      hasCustomExecutor: widget.restoreExecutor != null,
    );
    final ambientTier = resolveAmbientGlassTier(context);
    final stateTier = resolveEffectiveGlassTier(context, state.glassTier);
    final effectiveTier = ambientTier == GrassBagGlassTier.solid ||
            stateTier == GrassBagGlassTier.solid
        ? GrassBagGlassTier.solid
        : (ambientTier == GrassBagGlassTier.frosted ||
                stateTier == GrassBagGlassTier.frosted
            ? GrassBagGlassTier.frosted
            : GrassBagGlassTier.liquid);
    final isSolid = effectiveTier == GrassBagGlassTier.solid;
    final isLiquid = effectiveTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final useSolidSurface = isSolid || highContrast || reduceTransparency;

    final files = _diffResult?.files ?? const <WorkspaceCheckpointDiffFile>[];
    final stats = computeCheckpointSelectionStats(files, _selectedPaths);
    final activeFile = files.isEmpty
        ? null
        : (files.where((f) => f.path == _activePreviewPath).firstOrNull ??
            files.first);

    // Pure neutral obsidian glass in dark mode; luminous pure white glass in light mode.
    final sheetTint = t.isDark
        ? const Color(0xFF161616).withValues(alpha: isLiquid ? 0.78 : 0.88)
        : Colors.white.withValues(alpha: isLiquid ? 0.76 : 0.86);
    final hairlineColor = highContrast
        ? t.sepStrong
        : useSolidSurface
            ? t.sep
            : (t.isDark
                ? Colors.white.withValues(alpha: isLiquid ? 0.055 : 0.075)
                : Colors.black.withValues(alpha: isLiquid ? 0.055 : 0.075));
    final hairlineWidth = highContrast ? 1.0 : 0.5;

    final innerContent = GrassBagGlassTierScope(
      tier: effectiveTier,
      child: Material(
        type: MaterialType.transparency,
        child: LayoutBuilder(
          builder: (ctx, box) {
            final isWideLayout = box.maxWidth >= 660.0;
            final bodyWidget = _buildBody(
              ctx,
              t: t,
              state: state,
              availability: availability,
              files: files,
              activeFile: activeFile,
              stats: stats,
              canPartial: canPartial,
              glassTier: effectiveTier,
              highContrast: highContrast,
              reduceTransparency: reduceTransparency,
              isWideLayout: isWideLayout,
              hasBoundedHeight: box.hasBoundedHeight,
            );
            final useExpandedBody = isWideLayout &&
                box.hasBoundedHeight &&
                availability == CheckpointDiffAvailability.ready &&
                !_loading &&
                _loadError == null &&
                files.isNotEmpty;
            return Column(
              mainAxisSize: useExpandedBody ? MainAxisSize.max : MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildHeader(
                  ctx,
                  t,
                  availability,
                  stats,
                  files.isNotEmpty,
                  glassTier: effectiveTier,
                ),
                Container(
                  height: hairlineWidth,
                  color: hairlineColor,
                ),
                if (useExpandedBody)
                  Expanded(child: bodyWidget)
                else
                  Flexible(fit: FlexFit.loose, child: bodyWidget),
                if (availability == CheckpointDiffAvailability.ready &&
                    !_loading &&
                    _loadError == null &&
                    files.isNotEmpty)
                  _buildFooter(
                    ctx,
                    t: t,
                    stats: stats,
                    canPartial: canPartial,
                    glassTier: effectiveTier,
                    highContrast: highContrast,
                    reduceTransparency: reduceTransparency,
                    isWideLayout: isWideLayout,
                  ),
              ],
            );
          },
        ),
      ),
    );

    const sheetRadius = 30.0;
    if (useSolidSurface) {
      return DecoratedBox(
        key: const ValueKey('checkpoint-diff-sheet-surface'),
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
          child: innerContent,
        ),
      );
    }

    return GrassBagGlass(
      key: const ValueKey('checkpoint-diff-sheet-surface'),
      tier: effectiveTier,
      useSheetSettings: true,
      borderRadius: sheetRadius,
      tintColor: sheetTint,
      child: innerContent,
    );
  }

  Widget _buildHeader(
    BuildContext context,
    GrassBagTokens t,
    CheckpointDiffAvailability availability,
    CheckpointSelectionStats stats,
    bool hasFiles, {
    required GrassBagGlassTier glassTier,
  }) {
    final ckpt = widget.checkpoint;
    final metaParts = <String>[
      if (ckpt.branch.isNotEmpty) ckpt.branch,
      if (ckpt.formattedTime.isNotEmpty) ckpt.formattedTime,
      if (ckpt.shortSha.isNotEmpty) ckpt.shortSha,
    ];
    final addColor = t.isDark ? const Color(0xFF34D399) : const Color(0xFF0E9F6E);
    final delColor = t.isDark ? const Color(0xFFF87171) : const Color(0xFFE03E3E);
    final isSolid = glassTier == GrassBagGlassTier.solid;
    final isLiquid = glassTier == GrassBagGlassTier.liquid;
    final closeTint = isSolid
        ? (t.isDark ? t.fill2 : t.fill1)
        : (t.isDark
            ? Colors.white.withValues(alpha: isLiquid ? 0.085 : 0.11)
            : Colors.black.withValues(alpha: isLiquid ? 0.048 : 0.06));

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onVerticalDragUpdate: widget.onHeaderDragUpdate,
      onVerticalDragEnd: widget.onHeaderDragEnd,
      onDoubleTap: widget.onHeaderDoubleTap,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          widget.showDragHandle ? 9 : 14,
          14,
          12,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.showDragHandle)
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: 10),
                  decoration: BoxDecoration(
                    color: t.isDark
                        ? Colors.white.withValues(alpha: 0.24)
                        : Colors.black.withValues(alpha: 0.16),
                    borderRadius: BorderRadius.circular(99),
                  ),
                ),
              ),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                GrassBagFrostedIconBadge(
                  icon: CupertinoIcons.arrow_counterclockwise_circle_fill,
                  accent: t.primary,
                  size: 36,
                  borderRadius: 11,
                  iconSize: 18,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        ckpt.label,
                        key: const ValueKey('ckpt-header-title'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 16.0,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.3,
                          height: 1.24,
                          color: t.text,
                        ),
                      ),
                      const SizedBox(height: 2.5),
                      if (metaParts.isNotEmpty)
                        Text(
                          metaParts.join(' · '),
                          key: const ValueKey('ckpt-header-meta'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            fontFeatures: const [
                              FontFeature.tabularFigures(),
                            ],
                            color: t.text3,
                          ),
                        ),
                      if (availability == CheckpointDiffAvailability.ready &&
                          hasFiles) ...[
                        const SizedBox(height: 4),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '已选 ${stats.selectedFiles}/${stats.totalFiles} 文件',
                              key: const ValueKey('ckpt-header-selection'),
                              style: TextStyle(
                                fontSize: 11.6,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                                color: t.isDark ? t.primaryHi : t.primary,
                              ),
                            ),
                            const SizedBox(width: 7),
                            Text(
                              '+${stats.selectedAdditions}',
                              key: const ValueKey('ckpt-header-additions'),
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11.4,
                                fontWeight: FontWeight.w700,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                                color: addColor,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Text(
                              '-${stats.selectedDeletions}',
                              key: const ValueKey('ckpt-header-deletions'),
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11.4,
                                fontWeight: FontWeight.w700,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                                color: delColor,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                IgnorePointer(
                  ignoring: _restoring,
                  child: Opacity(
                    opacity: _restoring ? 0.45 : 1.0,
                    child: GrassBagGlassCircleButton(
                      key: const ValueKey('ckpt-close-btn'),
                      icon: CupertinoIcons.xmark,
                      tooltip: '关闭快照差异预览',
                      tier: glassTier,
                      size: 32,
                      iconSize: 13.5,
                      iconColor: t.text2,
                      tintColor: closeTint,
                      onTap: () => widget.onClose?.call(null),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(
    BuildContext context, {
    required GrassBagTokens t,
    required GrassBagAppState state,
    required CheckpointDiffAvailability availability,
    required List<WorkspaceCheckpointDiffFile> files,
    required WorkspaceCheckpointDiffFile? activeFile,
    required CheckpointSelectionStats stats,
    required bool canPartial,
    required GrassBagGlassTier glassTier,
    required bool highContrast,
    required bool reduceTransparency,
    required bool isWideLayout,
    required bool hasBoundedHeight,
  }) {
    if (availability != CheckpointDiffAvailability.ready) {
      return _buildUnavailableState(context, t, state, availability);
    }

    if (_loading) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 44),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const GrassBagLoadingIndicator(
              radius: 13.0,
              semanticLabel: '正在加载快照差异',
            ),
            const SizedBox(height: 14),
            Text(
              '正在比对快照与当前工作区差异…',
              style: TextStyle(
                fontSize: 13.0,
                fontWeight: FontWeight.w500,
                color: t.text2,
              ),
            ),
          ],
        ),
      );
    }

    if (_loadError != null) {
      return SingleChildScrollView(
        physics: const BouncingScrollPhysics(),
        child: GrassBagFramelessEmptyState(
          key: const ValueKey('ckpt-empty-error'),
          icon: CupertinoIcons.exclamationmark_triangle_fill,
          accentColor: t.warn,
          title: '无法读取快照差异',
          subtitle: _loadError!,
          actionLabel: '重新加载',
          actionIcon: CupertinoIcons.refresh,
          onAction: () => unawaited(_loadDiff()),
          secondaryActionLabel: '关闭',
          onSecondaryAction: () => widget.onClose?.call(null),
        ),
      );
    }

    if (files.isEmpty) {
      return SingleChildScrollView(
        physics: const BouncingScrollPhysics(),
        child: GrassBagFramelessEmptyState(
          key: const ValueKey('ckpt-empty-no-diff'),
          icon: CupertinoIcons.checkmark_seal_fill,
          accentColor: t.ok,
          title: '当前工作区与该快照完全一致',
          subtitle: '未检测到任何新增、修改或删除文件，无需执行回滚操作。',
          actionLabel: '重新比对',
          actionIcon: CupertinoIcons.refresh,
          primaryAction: false,
          onAction: () => unawaited(_loadDiff()),
          secondaryActionLabel: '返回',
          onSecondaryAction: () => widget.onClose?.call(null),
        ),
      );
    }

    if (isWideLayout) {
      final useSolidSurface = glassTier == GrassBagGlassTier.solid ||
          highContrast ||
          reduceTransparency;
      return Row(
        crossAxisAlignment: hasBoundedHeight
            ? CrossAxisAlignment.stretch
            : CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 332,
            child: SingleChildScrollView(
              physics: const BouncingScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(14, 12, 12, 14),
              child: _buildFileSelectionColumn(
                context,
                t: t,
                files: files,
                activeFile: activeFile,
                stats: stats,
                canPartial: canPartial,
                glassTier: glassTier,
                highContrast: highContrast,
                reduceTransparency: reduceTransparency,
              ),
            ),
          ),
          if (hasBoundedHeight)
            Container(
              width: highContrast ? 1.0 : 0.5,
              color: highContrast
                  ? t.sepStrong
                  : useSolidSurface
                      ? t.sep
                      : (t.isDark
                          ? Colors.white.withValues(
                              alpha: glassTier == GrassBagGlassTier.liquid
                                  ? 0.055
                                  : 0.075,
                            )
                          : Colors.black.withValues(
                              alpha: glassTier == GrassBagGlassTier.liquid
                                  ? 0.055
                                  : 0.075,
                            )),
            ),
          Expanded(
            child: SingleChildScrollView(
              physics: const BouncingScrollPhysics(),
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
              child: activeFile == null
                  ? const SizedBox.shrink()
                  : _buildDiffPreviewPanel(
                      context,
                      t: t,
                      file: activeFile,
                      truncatedOverall: _diffResult?.truncated == true,
                      glassTier: glassTier,
                      highContrast: highContrast,
                      reduceTransparency: reduceTransparency,
                    ),
            ),
          ),
        ],
      );
    }

    return SingleChildScrollView(
      physics: const BouncingScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          _buildFileSelectionColumn(
            context,
            t: t,
            files: files,
            activeFile: activeFile,
            stats: stats,
            canPartial: canPartial,
            glassTier: glassTier,
            highContrast: highContrast,
            reduceTransparency: reduceTransparency,
          ),
          if (activeFile != null) ...[
            const SizedBox(height: 12),
            _buildDiffPreviewPanel(
              context,
              t: t,
              file: activeFile,
              truncatedOverall: _diffResult?.truncated == true,
              glassTier: glassTier,
              highContrast: highContrast,
              reduceTransparency: reduceTransparency,
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildUnavailableState(
    BuildContext context,
    GrassBagTokens t,
    GrassBagAppState state,
    CheckpointDiffAvailability availability,
  ) {
    final kernelName = state.kernel.kernelShortName;
    final (IconData icon, Color accent, String title, String subtitle,
        String? primaryLabel, IconData? primaryIcon, VoidCallback? onPrimary) =
        switch (availability) {
      CheckpointDiffAvailability.temporaryChatUnsupported => (
          CupertinoIcons.lock_shield_fill,
          t.primary,
          '临时聊天不支持快照回滚',
          '临时聊天在独立沙箱中运行，不写入持久化 Git 快照；切换至常规工作区会话后即可预览并局部回滚。',
          '知道了',
          null,
          () => widget.onClose?.call(null),
        ),
      CheckpointDiffAvailability.kernelUnsupported => (
          CupertinoIcons.cube_box,
          t.text2,
          '当前内核暂不支持快照差异预览',
          '$kernelName 未声明工作区文件差异与快照能力，已自动降级为只读保护模式。',
          '返回',
          null,
          () => widget.onClose?.call(null),
        ),
      CheckpointDiffAvailability.directModeUnsupported => (
          CupertinoIcons.link,
          t.warn,
          '直连模式暂不支持快照差异预览',
          '局部回滚与逐文件差异比对需要启用 GrassBag 桥接服务，请在连接管理中切换桥接主机。',
          '关闭',
          null,
          () => widget.onClose?.call(null),
        ),
      CheckpointDiffAvailability.offline => (
          CupertinoIcons.wifi_exclamationmark,
          t.warn,
          '尚未连接到在线主机',
          '连接主机后即可实时读取快照差异并按文件勾选局部回滚。',
          '重试连接',
          CupertinoIcons.refresh,
          () {
            unawaited(
              ref
                  .read(appProvider.notifier)
                  .probeAndRefreshHost(state.activeHostId),
            );
          },
        ),
      CheckpointDiffAvailability.hostCapabilityUnsupported => (
          CupertinoIcons.sparkles,
          t.dusk,
          '当前主机暂不支持逐文件差异预览',
          '可升级远端桥接服务以开启局部回滚预览，或直接执行整库回滚（仍会自动备份当前改动）。',
          '整库回滚到此快照',
          CupertinoIcons.arrow_counterclockwise,
          () => unawaited(_executeRollback(forceFullRestore: true)),
        ),
      CheckpointDiffAvailability.noWorkspace => (
          CupertinoIcons.folder,
          t.text2,
          '当前会话未绑定工作区目录',
          '选择包含 Git 仓库的工作区后即可查看快照差异并按文件回滚。',
          '关闭',
          null,
          () => widget.onClose?.call(null),
        ),
      CheckpointDiffAvailability.ready => (
          CupertinoIcons.checkmark_seal_fill,
          t.ok,
          '已就绪',
          '',
          null,
          null,
          null,
        ),
    };

    return SingleChildScrollView(
      physics: const BouncingScrollPhysics(),
      child: GrassBagFramelessEmptyState(
        key: ValueKey('ckpt-unavailable-${availability.name}'),
        icon: icon,
        accentColor: accent,
        title: title,
        subtitle: subtitle,
        actionLabel: primaryLabel,
        actionIcon: primaryIcon,
        primaryAction:
            availability == CheckpointDiffAvailability.hostCapabilityUnsupported,
        onAction: onPrimary,
        secondaryActionLabel:
            availability == CheckpointDiffAvailability.hostCapabilityUnsupported
                ? '取消'
                : null,
        onSecondaryAction:
            availability == CheckpointDiffAvailability.hostCapabilityUnsupported
                ? () => widget.onClose?.call(null)
                : null,
      ),
    );
  }

  Widget _buildFileSelectionColumn(
    BuildContext context, {
    required GrassBagTokens t,
    required List<WorkspaceCheckpointDiffFile> files,
    required WorkspaceCheckpointDiffFile? activeFile,
    required CheckpointSelectionStats stats,
    required bool canPartial,
    required GrassBagGlassTier glassTier,
    required bool highContrast,
    required bool reduceTransparency,
  }) {
    final isSolid = glassTier == GrassBagGlassTier.solid;
    final isLiquid = glassTier == GrassBagGlassTier.liquid;
    final useSolidSurface = isSolid || highContrast || reduceTransparency;
    final rowDividerColor = highContrast
        ? t.sepStrong
        : useSolidSurface
            ? t.sep
            : (t.isDark
                ? Colors.white.withValues(alpha: isLiquid ? 0.05 : 0.07)
                : Colors.black.withValues(alpha: isLiquid ? 0.047 : 0.067));
    final checklistBg = useSolidSurface
        ? Color.alphaBlend(t.fill1, t.cardSolid)
        : (t.isDark
            ? const Color(0xFF1C1C1E).withValues(alpha: isLiquid ? 0.66 : 0.78)
            : Colors.white.withValues(alpha: isLiquid ? 0.68 : 0.78));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // Selection toolbar: count + select all / deselect all / invert
        Padding(
          padding: const EdgeInsets.only(left: 2, right: 2, bottom: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  canPartial
                      ? '勾选需回滚的文件 (${stats.selectedFiles}/${stats.totalFiles})'
                      : '将恢复的全部变更文件 (${stats.totalFiles})',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.2,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                    color: t.text2,
                  ),
                ),
              ),
              if (canPartial) ...[
                const SizedBox(width: 6),
                _MiniActionPill(
                  key: const ValueKey('ckpt-select-all-btn'),
                  label: stats.allSelected ? '取消全选' : '全选',
                  enabled: !_restoring,
                  onTap: () => _toggleSelectAll(files),
                ),
                const SizedBox(width: 5),
                _MiniActionPill(
                  key: const ValueKey('ckpt-invert-select-btn'),
                  label: '反选',
                  enabled: !_restoring,
                  onTap: () => _invertSelection(files),
                ),
              ],
            ],
          ),
        ),
        if (!canPartial)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: useSolidSurface
                ? DecoratedBox(
                    decoration: ShapeDecoration(
                      color: Color.alphaBlend(t.warnSoft, t.cardSolid),
                      shape: RoundedSuperellipseBorder(
                        borderRadius: BorderRadius.circular(12),
                        side: highContrast
                            ? BorderSide(color: t.sepStrong, width: 1.0)
                            : BorderSide.none,
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 7,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            CupertinoIcons.info_circle_fill,
                            size: 13.5,
                            color: t.warn,
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              '当前远端主机仅支持整库恢复，确认后将恢复下方全部变更文件。',
                              style: TextStyle(
                                fontSize: 11.4,
                                height: 1.35,
                                color: t.text,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                : GrassBagFresnelGlassSurface(
                    borderRadius: 12,
                    innerWell: true,
                    paintTopSheen: false,
                    tintColor: t.warnSoft,
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    child: Row(
                      children: [
                        Icon(
                          CupertinoIcons.info_circle_fill,
                          size: 13.5,
                          color: t.warn,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '当前远端主机仅支持整库恢复，确认后将恢复下方全部变更文件。',
                            style: TextStyle(
                              fontSize: 11.4,
                              height: 1.35,
                              color: t.text,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
        // Single flat GrassBagNeutralGlassCard for the file checklist (zero box-in-box!)
        GrassBagNeutralGlassCard(
          key: const ValueKey('ckpt-file-checklist-card'),
          borderRadius: 18,
          padding: EdgeInsets.zero,
          surfaceStyle: useSolidSurface ? MiniAppSurfaceStyle.solid : null,
          backgroundColor: checklistBg,
          borderColor: highContrast
              ? t.sepStrong
              : (useSolidSurface ? t.sep : null),
          borderWidth: highContrast ? 1.0 : (useSolidSurface ? 0.5 : null),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < files.length; i++) ...[
                if (i > 0)
                  Padding(
                    padding: const EdgeInsets.only(left: 44),
                    child: Container(
                      height: highContrast ? 1.0 : 0.5,
                      color: rowDividerColor,
                    ),
                  ),
                _CheckpointFileRow(
                  file: files[i],
                  checked: !canPartial || _selectedPaths.contains(files[i].path),
                  checkboxEnabled: canPartial && !_restoring,
                  isPreviewing: activeFile?.path == files[i].path,
                  onToggleCheck: () => _toggleFileSelection(files[i].path),
                  onSelectPreview: () => _selectPreviewFile(files[i].path),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildDiffPreviewPanel(
    BuildContext context, {
    required GrassBagTokens t,
    required WorkspaceCheckpointDiffFile file,
    required bool truncatedOverall,
    required GrassBagGlassTier glassTier,
    required bool highContrast,
    required bool reduceTransparency,
  }) {
    final isLiquid = glassTier == GrassBagGlassTier.liquid;
    final useSolidSurface =
        glassTier == GrassBagGlassTier.solid || highContrast || reduceTransparency;
    final infoCardBg = useSolidSurface
        ? Color.alphaBlend(t.fill1, t.cardSolid)
        : (t.isDark
            ? const Color(0xFF1A1A1A).withValues(alpha: isLiquid ? 0.74 : 0.84)
            : Colors.white.withValues(alpha: isLiquid ? 0.70 : 0.80));
    final addColor = t.isDark ? const Color(0xFF34D399) : const Color(0xFF0E9F6E);
    final delColor = t.isDark ? const Color(0xFFF87171) : const Color(0xFFE03E3E);
    final statusMeta = _statusVisual(file.status, t);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, right: 2, bottom: 7),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2),
                decoration: ShapeDecoration(
                  color: statusMeta.bg,
                  shape: RoundedSuperellipseBorder(
                    borderRadius: BorderRadius.circular(6),
                  ),
                ),
                child: Text(
                  statusMeta.label,
                  style: TextStyle(
                    fontSize: 10.4,
                    fontWeight: FontWeight.w700,
                    color: statusMeta.fg,
                  ),
                ),
              ),
              const SizedBox(width: 7),
              Expanded(
                child: _CheckpointHorizontalCodeScroller(
                  child: Text(
                    file.path,
                    key: const ValueKey('ckpt-preview-file-path'),
                    maxLines: 1,
                    softWrap: false,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12.0,
                      fontWeight: FontWeight.w600,
                      color: t.text,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              if (file.binary)
                Text(
                  '二进制',
                  style: TextStyle(
                    fontSize: 11.0,
                    fontWeight: FontWeight.w600,
                    color: t.text3,
                  ),
                )
              else ...[
                if (file.additions > 0)
                  Text(
                    '+${file.additions}',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.2,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: addColor,
                    ),
                  ),
                if (file.deletions > 0) ...[
                  const SizedBox(width: 4),
                  Text(
                    '-${file.deletions}',
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.2,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                      color: delColor,
                    ),
                  ),
                ],
              ],
            ],
          ),
        ),
        if (file.status == 'added')
          Padding(
            padding: const EdgeInsets.only(bottom: 7),
            child: Text(
              '该文件为快照之后新增，勾选回滚后将从工作区移除。',
              style: TextStyle(
                fontSize: 11.3,
                color: t.text3,
              ),
            ),
          ),
        if (file.binary)
          GrassBagNeutralGlassCard(
            key: const ValueKey('ckpt-diff-binary-card'),
            borderRadius: 15,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
            surfaceStyle: useSolidSurface ? MiniAppSurfaceStyle.solid : null,
            backgroundColor: infoCardBg,
            borderColor: highContrast
                ? t.sepStrong
                : (useSolidSurface ? t.sep : null),
            borderWidth: highContrast ? 1.0 : (useSolidSurface ? 0.5 : null),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(CupertinoIcons.doc_fill, size: 17, color: t.text3),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '二进制文件变更，支持按文件勾选回滚，暂不展示逐行文本差异。',
                    style: TextStyle(fontSize: 12.2, color: t.text2),
                  ),
                ),
              ],
            ),
          )
        else if (file.diff.trim().isEmpty)
          GrassBagNeutralGlassCard(
            key: const ValueKey('ckpt-diff-empty-card'),
            borderRadius: 15,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 22),
            surfaceStyle: useSolidSurface ? MiniAppSurfaceStyle.solid : null,
            backgroundColor: infoCardBg,
            borderColor: highContrast
                ? t.sepStrong
                : (useSolidSurface ? t.sep : null),
            borderWidth: highContrast ? 1.0 : (useSolidSurface ? 0.5 : null),
            child: Text(
              '该文件仅存在元数据或空文件差异，可直接勾选回滚。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.2, color: t.text2),
            ),
          )
        else
          _CheckpointUnifiedDiffBox(
            key: ValueKey('ckpt-diff-box-${file.path}'),
            diffText: file.diff,
            truncatedNotice: file.truncated || truncatedOverall,
          ),
      ],
    );
  }

  Widget _buildFooter(
    BuildContext context, {
    required GrassBagTokens t,
    required CheckpointSelectionStats stats,
    required bool canPartial,
    required GrassBagGlassTier glassTier,
    required bool highContrast,
    required bool reduceTransparency,
    required bool isWideLayout,
  }) {
    final String confirmLabel;
    if (_restoring) {
      confirmLabel = '正在回滚…';
    } else if (!canPartial) {
      confirmLabel = '整库回滚 (${stats.totalFiles} 个文件)';
    } else if (stats.noneSelected) {
      confirmLabel = '请选择要回滚的文件';
    } else if (stats.allSelected) {
      confirmLabel = '回滚全部 ${stats.totalFiles} 个文件';
    } else {
      confirmLabel = '回滚所选 ${stats.selectedFiles} 个文件';
    }

    final confirmEnabled =
        !_restoring && (!canPartial || !stats.noneSelected);

    final backupToggleRow = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _restoring
          ? null
          : () {
              GrassBagHaptics.selection();
              setState(() {
                _createBackupBeforeRestore = !_createBackupBeforeRestore;
              });
            },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
        child: Row(
          children: [
            Icon(
              _createBackupBeforeRestore
                  ? CupertinoIcons.shield_lefthalf_fill
                  : CupertinoIcons.exclamationmark_shield_fill,
              size: 17,
              color: _createBackupBeforeRestore ? t.ok : t.warn,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    '回滚前先为当前改动创建保护快照',
                    style: TextStyle(
                      fontSize: 12.8,
                      fontWeight: FontWeight.w600,
                      color: t.text,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Text(
                    _createBackupBeforeRestore
                        ? '默认开启 · 回滚后仍可随时撤销恢复'
                        : '已关闭保护备份 · 将直接覆盖所选文件的本地改动',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.1,
                      color: _createBackupBeforeRestore ? t.text3 : t.warn,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            IgnorePointer(
              ignoring: _restoring,
              child: GrassBagGlassSwitch(
                key: const ValueKey('ckpt-auto-backup-switch'),
                value: _createBackupBeforeRestore,
                tier: glassTier,
                activeColor: t.ok,
                onChanged: (v) {
                  if (_restoring) return;
                  setState(() => _createBackupBeforeRestore = v);
                },
              ),
            ),
          ],
        ),
      ),
    );

    final cancelButton = GrassBagIos27ActionButton(
      key: const ValueKey('ckpt-cancel-btn'),
      label: '取消',
      variant: GrassBagIos27ButtonStyle.secondary,
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      enabled: !_restoring,
      onTap: () => widget.onClose?.call(null),
    );

    final confirmButton = GrassBagIos27ActionButton(
      key: const ValueKey('ckpt-confirm-rollback-btn'),
      label: confirmLabel,
      icon: CupertinoIcons.arrow_counterclockwise,
      variant: _createBackupBeforeRestore
          ? GrassBagIos27ButtonStyle.primary
          : GrassBagIos27ButtonStyle.destructive,
      height: 40,
      padding: const EdgeInsets.symmetric(horizontal: 18),
      expanded: !isWideLayout,
      loading: _restoring,
      enabled: confirmEnabled,
      onTap: confirmEnabled ? () => unawaited(_executeRollback()) : null,
    );

    final isSolid = glassTier == GrassBagGlassTier.solid;
    final isLiquid = glassTier == GrassBagGlassTier.liquid;
    final useSolidSurface = isSolid || highContrast || reduceTransparency;
    final footerBg = useSolidSurface
        ? (t.isDark
            ? Color.lerp(t.cardSolid, Colors.black, 0.16)!
            : Color.alphaBlend(t.fill1, t.cardSolid))
        : (t.isDark
            ? const Color(0xFF101010).withValues(alpha: isLiquid ? 0.56 : 0.70)
            : Colors.white.withValues(alpha: isLiquid ? 0.52 : 0.66));

    final errorBannerContent = Row(
      children: [
        Icon(
          CupertinoIcons.exclamationmark_circle_fill,
          size: 14,
          color: t.err,
        ),
        const SizedBox(width: 7),
        Expanded(
          child: Text(
            _restoreError ?? '',
            style: TextStyle(
              fontSize: 11.8,
              fontWeight: FontWeight.w500,
              color: t.isDark ? const Color(0xFFFECACA) : t.err,
            ),
          ),
        ),
      ],
    );

    return Container(
      decoration: BoxDecoration(
        color: footerBg,
        border: highContrast
            ? Border(top: BorderSide(color: t.sepStrong, width: 1.0))
            : null,
      ),
      padding: const EdgeInsets.fromLTRB(14, 11, 14, 14),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_restoreError != null) ...[
            Padding(
              padding: const EdgeInsets.only(bottom: 9),
              child: useSolidSurface
                  ? DecoratedBox(
                      key: const ValueKey('ckpt-restore-error-banner'),
                      decoration: ShapeDecoration(
                        color: Color.alphaBlend(t.errSoft, t.cardSolid),
                        shape: RoundedSuperellipseBorder(
                          borderRadius: BorderRadius.circular(12),
                          side: highContrast
                              ? BorderSide(color: t.sepStrong, width: 1.0)
                              : BorderSide.none,
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 7.5,
                        ),
                        child: errorBannerContent,
                      ),
                    )
                  : GrassBagFresnelGlassSurface(
                      key: const ValueKey('ckpt-restore-error-banner'),
                      borderRadius: 12,
                      innerWell: true,
                      paintTopSheen: false,
                      tintColor: t.errSoft,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 7.5,
                      ),
                      child: errorBannerContent,
                    ),
            ),
          ],
          if (isWideLayout)
            Row(
              children: [
                Expanded(child: backupToggleRow),
                const SizedBox(width: 16),
                cancelButton,
                const SizedBox(width: 10),
                confirmButton,
              ],
            )
          else ...[
            backupToggleRow,
            const SizedBox(height: 11),
            Row(
              children: [
                cancelButton,
                const SizedBox(width: 10),
                Expanded(child: confirmButton),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _MiniActionPill extends StatelessWidget {
  const _MiniActionPill({
    super.key,
    required this.label,
    required this.onTap,
    this.enabled = true,
  });

  final String label;
  final VoidCallback onTap;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final useSolidSurface = isSolid || highContrast || reduceTransparency;
    final pillColor = useSolidSurface
        ? (t.isDark ? t.fill2 : t.fill1)
        : (t.isDark
            ? Colors.white.withValues(alpha: isLiquid ? 0.08 : 0.105)
            : Colors.black.withValues(alpha: isLiquid ? 0.048 : 0.06));
    return GrassBagSpringTap(
      enabled: enabled,
      onTap: onTap,
      pressedScale: 0.94,
      haptic: false,
      borderRadius: 99,
      child: Opacity(
        opacity: enabled ? 1.0 : 0.45,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 9.5, vertical: 4),
          decoration: ShapeDecoration(
            color: pillColor,
            shape: StadiumBorder(
              side: highContrast
                  ? BorderSide(color: t.sepStrong, width: 0.9)
                  : BorderSide.none,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 11.4,
              fontWeight: FontWeight.w600,
              color: t.text2,
            ),
          ),
        ),
      ),
    );
  }
}

({String shortTag, String label, Color fg, Color bg}) _statusVisual(
  String status,
  GrassBagTokens t,
) {
  switch (status.toLowerCase()) {
    case 'added':
      final fg = t.isDark ? const Color(0xFF34D399) : const Color(0xFF0E9F6E);
      return (
        shortTag: 'A',
        label: '新增',
        fg: fg,
        bg: fg.withValues(alpha: t.isDark ? 0.18 : 0.11),
      );
    case 'deleted':
      final fg = t.isDark ? const Color(0xFFF87171) : const Color(0xFFE03E3E);
      return (
        shortTag: 'D',
        label: '删除',
        fg: fg,
        bg: fg.withValues(alpha: t.isDark ? 0.18 : 0.11),
      );
    case 'renamed':
      final fg = t.warn;
      return (
        shortTag: 'R',
        label: '重命名',
        fg: fg,
        bg: fg.withValues(alpha: t.isDark ? 0.18 : 0.12),
      );
    default:
      final fg = t.isDark ? t.primaryHi : t.primary;
      return (
        shortTag: 'M',
        label: '修改',
        fg: fg,
        bg: fg.withValues(alpha: t.isDark ? 0.18 : 0.11),
      );
  }
}

class _CheckpointFileRow extends StatelessWidget {
  const _CheckpointFileRow({
    required this.file,
    required this.checked,
    required this.checkboxEnabled,
    required this.isPreviewing,
    required this.onToggleCheck,
    required this.onSelectPreview,
  });

  final WorkspaceCheckpointDiffFile file;
  final bool checked;
  final bool checkboxEnabled;
  final bool isPreviewing;
  final VoidCallback onToggleCheck;
  final VoidCallback onSelectPreview;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final reduceMotion = GrassBagMotion.reduceMotion(context);
    final slash = file.path.lastIndexOf('/');
    final fileName = slash >= 0 ? file.path.substring(slash + 1) : file.path;
    final dirPath = slash > 0 ? file.path.substring(0, slash) : '';
    final status = _statusVisual(file.status, t);
    final addColor = t.isDark ? const Color(0xFF34D399) : const Color(0xFF0E9F6E);
    final delColor = t.isDark ? const Color(0xFFF87171) : const Color(0xFFE03E3E);

    final rowBg = isPreviewing
        ? t.primary.withValues(
            alpha: t.isDark
                ? (isLiquid ? 0.12 : 0.14)
                : (isLiquid ? 0.068 : 0.085),
          )
        : Colors.transparent;

    return ColoredBox(
      color: rowBg,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          // Accessible per-file checkbox (44x44 touch target)
          Semantics(
            checked: checked,
            enabled: checkboxEnabled,
            label: '勾选回滚 $fileName',
            child: GrassBagSpringTap(
              key: ValueKey('ckpt-file-checkbox-${file.path}'),
              enabled: checkboxEnabled,
              onTap: onToggleCheck,
              pressedScale: 0.90,
              haptic: false,
              minHitWidth: 44,
              minHitHeight: 44,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
                child: AnimatedContainer(
                  duration: reduceMotion
                      ? Duration.zero
                      : const Duration(milliseconds: 140),
                  curve: Curves.easeOutCubic,
                  width: 21,
                  height: 21,
                  alignment: Alignment.center,
                  decoration: ShapeDecoration(
                    color: checked
                        ? t.primary
                        : (t.isDark
                            ? Colors.white.withValues(alpha: 0.06)
                            : Colors.black.withValues(alpha: 0.035)),
                    shape: RoundedSuperellipseBorder(
                      borderRadius: BorderRadius.circular(6.5),
                      side: checked
                          ? BorderSide.none
                          : BorderSide(
                              color: highContrast
                                  ? t.sepStrong
                                  : (t.isDark
                                      ? Colors.white.withValues(alpha: 0.18)
                                      : Colors.black.withValues(alpha: 0.14)),
                              width: highContrast ? 1.2 : 0.8,
                            ),
                    ),
                  ),
                  child: checked
                      ? Icon(
                          CupertinoIcons.check_mark,
                          size: 13,
                          color: t.onPrimary,
                        )
                      : null,
                ),
              ),
            ),
          ),
          // File info & tap-to-preview region
          Expanded(
            child: GestureDetector(
              key: ValueKey('ckpt-file-row-${file.path}'),
              behavior: HitTestBehavior.opaque,
              onTap: onSelectPreview,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(0, 9.5, 12, 9.5),
                child: Row(
                  children: [
                    Container(
                      width: 20,
                      height: 20,
                      alignment: Alignment.center,
                      decoration: ShapeDecoration(
                        color: status.bg,
                        shape: RoundedSuperellipseBorder(
                          borderRadius: BorderRadius.circular(6),
                        ),
                      ),
                      child: Text(
                        status.shortTag,
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 10.6,
                          fontWeight: FontWeight.w800,
                          color: status.fg,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            fileName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.0,
                              fontWeight: isPreviewing
                                  ? FontWeight.w700
                                  : FontWeight.w600,
                              color: checked ? t.text : t.text2,
                            ),
                          ),
                          if (dirPath.isNotEmpty) ...[
                            const SizedBox(height: 1),
                            Text(
                              dirPath,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 10.6,
                                color: t.text3,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (file.binary)
                      Text(
                        'BIN',
                        style: TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 10.5,
                          fontWeight: FontWeight.w600,
                          color: t.text3,
                        ),
                      )
                    else
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (file.additions > 0)
                            Text(
                              '+${file.additions}',
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11.2,
                                fontWeight: FontWeight.w700,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                                color: addColor,
                              ),
                            ),
                          if (file.deletions > 0) ...[
                            const SizedBox(width: 4),
                            Text(
                              '-${file.deletions}',
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 11.2,
                                fontWeight: FontWeight.w700,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                                color: delColor,
                              ),
                            ),
                          ],
                        ],
                      ),
                    const SizedBox(width: 5),
                    Icon(
                      CupertinoIcons.chevron_right,
                      size: 12,
                      color: isPreviewing
                          ? (t.isDark ? t.primaryHi : t.primary)
                          : t.text3.withValues(alpha: 0.65),
                    ),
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

enum _CkptDiffLineKind { hunk, add, del, context, meta }

class _CkptParsedDiffLine {
  const _CkptParsedDiffLine({
    required this.kind,
    required this.text,
    this.oldLine,
    this.newLine,
    this.prefix = '',
    this.hunkRange,
    this.hunkContext,
    this.hunkIndex = 0,
  });

  final _CkptDiffLineKind kind;
  final String text;
  final int? oldLine;
  final int? newLine;
  final String prefix;
  final String? hunkRange;
  final String? hunkContext;
  final int hunkIndex;
}

class _CkptDiffSection {
  const _CkptDiffSection.hunk(this.hunkLine) : codeRows = const [];
  const _CkptDiffSection.code(this.codeRows) : hunkLine = null;

  final _CkptParsedDiffLine? hunkLine;
  final List<_CkptParsedDiffLine> codeRows;
}

/// U3-calibrated dual-line-number gutter Unified Diff viewer (`12.0 / 1.52`,
/// `forceStrutHeight: true`, pinned `old | new` tabular gutter + 2.5px semantic
/// rail + pure-alpha horizontal edge fade).
class _CheckpointUnifiedDiffBox extends StatefulWidget {
  const _CheckpointUnifiedDiffBox({
    super.key,
    required this.diffText,
    this.truncatedNotice = false,
  });

  final String diffText;
  final bool truncatedNotice;

  @override
  State<_CheckpointUnifiedDiffBox> createState() =>
      _CheckpointUnifiedDiffBoxState();
}

class _CheckpointUnifiedDiffBoxState extends State<_CheckpointUnifiedDiffBox> {
  static final RegExp _hunkHeaderRe = RegExp(
    r'^@@\s+-(\d+)(?:,(\d+))?\s+\+(\d+)(?:,(\d+))?\s+@@(.*)$',
  );
  static const double _kDiffFontSize = 12.0;
  static const double _kDiffLineHeight = 1.52;
  static const StrutStyle _kDiffStrut = StrutStyle(
    fontFamily: 'monospace',
    fontSize: _kDiffFontSize,
    height: _kDiffLineHeight,
    forceStrutHeight: true,
  );
  static const List<FontFeature> _kTabularFeatures = [
    FontFeature.tabularFigures(),
  ];

  List<_CkptDiffSection> _sections = const [];
  int _oldDigits = 2;
  int _newDigits = 2;
  double _codeContentWidth = 240.0;

  @override
  void initState() {
    super.initState();
    _rebuildCache();
  }

  @override
  void didUpdateWidget(covariant _CheckpointUnifiedDiffBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.diffText != widget.diffText) {
      _rebuildCache();
    }
  }

  void _rebuildCache() {
    final rawAll = widget.diffText.split('\n');
    var end = rawAll.length;
    while (end > 1 && rawAll[end - 1].isEmpty) {
      end--;
    }
    final trimmedRaw = rawAll.sublist(0, end);
    final hasHunkHeader = trimmedRaw.any((l) => l.startsWith('@@'));

    final parsedAll = <_CkptParsedDiffLine>[];
    var oldCur = 1;
    var newCur = 1;
    var hunkIdx = 0;

    for (final raw in trimmedRaw) {
      if (hasHunkHeader &&
          (raw.startsWith('diff --git ') ||
              raw.startsWith('new file mode ') ||
              raw.startsWith('deleted file mode ') ||
              raw.startsWith('index ') ||
              raw.startsWith('--- ') ||
              raw.startsWith('+++ '))) {
        continue;
      }
      final expanded = expandTabs(raw);
      if (expanded.startsWith('@@')) {
        final match = _hunkHeaderRe.firstMatch(expanded);
        if (match != null) {
          oldCur = int.tryParse(match.group(1) ?? '') ?? oldCur;
          newCur = int.tryParse(match.group(3) ?? '') ?? newCur;
          final oldSpan = match.group(2) != null
              ? '${match.group(1)},${match.group(2)}'
              : '${match.group(1)}';
          final newSpan = match.group(4) != null
              ? '${match.group(3)},${match.group(4)}'
              : '${match.group(3)}';
          final ctx = (match.group(5) ?? '').trim();
          parsedAll.add(
            _CkptParsedDiffLine(
              kind: _CkptDiffLineKind.hunk,
              text: expanded,
              hunkRange: '@@ -$oldSpan +$newSpan @@',
              hunkContext: ctx,
              hunkIndex: hunkIdx++,
            ),
          );
        } else {
          parsedAll.add(
            _CkptParsedDiffLine(
              kind: _CkptDiffLineKind.hunk,
              text: expanded,
              hunkRange: expanded,
              hunkContext: '',
              hunkIndex: hunkIdx++,
            ),
          );
        }
      } else if (expanded.startsWith('+') && !expanded.startsWith('+++')) {
        parsedAll.add(
          _CkptParsedDiffLine(
            kind: _CkptDiffLineKind.add,
            newLine: newCur++,
            prefix: '+',
            text: expanded.substring(1),
          ),
        );
      } else if (expanded.startsWith('-') && !expanded.startsWith('---')) {
        parsedAll.add(
          _CkptParsedDiffLine(
            kind: _CkptDiffLineKind.del,
            oldLine: oldCur++,
            prefix: '-',
            text: expanded.substring(1),
          ),
        );
      } else if (expanded.startsWith('\\')) {
        parsedAll.add(
          _CkptParsedDiffLine(
            kind: _CkptDiffLineKind.meta,
            text: expanded,
          ),
        );
      } else {
        final body = expanded.startsWith(' ') ? expanded.substring(1) : expanded;
        parsedAll.add(
          _CkptParsedDiffLine(
            kind: _CkptDiffLineKind.context,
            oldLine: oldCur++,
            newLine: newCur++,
            prefix: ' ',
            text: body,
          ),
        );
      }
    }

    var maxOld = 9;
    var maxNew = 9;
    var maxCodePx = 220.0;
    for (final row in parsedAll) {
      if (row.oldLine != null && row.oldLine! > maxOld) maxOld = row.oldLine!;
      if (row.newLine != null && row.newLine! > maxNew) maxNew = row.newLine!;
      if (row.kind != _CkptDiffLineKind.hunk) {
        final px = estimateMonospaceLinePx(row.text, fontSize: _kDiffFontSize) +
            40.0;
        if (px > maxCodePx) maxCodePx = px;
      }
    }
    _oldDigits = math.max(2, maxOld.toString().length);
    _newDigits = math.max(2, maxNew.toString().length);
    _codeContentWidth = maxCodePx.clamp(220.0, 3400.0);

    final sections = <_CkptDiffSection>[];
    var bucket = <_CkptParsedDiffLine>[];
    for (final row in parsedAll) {
      if (row.kind == _CkptDiffLineKind.hunk) {
        if (bucket.isNotEmpty) {
          sections.add(_CkptDiffSection.code(bucket));
          bucket = <_CkptParsedDiffLine>[];
        }
        sections.add(_CkptDiffSection.hunk(row));
      } else {
        bucket.add(row);
      }
    }
    if (bucket.isNotEmpty) {
      sections.add(_CkptDiffSection.code(bucket));
    }
    _sections = sections;
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final isLiquid = ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final useSolidSurface = isSolid || highContrast || reduceTransparency;
    final textScale =
        MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 1.8);
    final diffScaler = TextScaler.linear(textScale);
    final rowHeight =
        (_kDiffFontSize * _kDiffLineHeight * textScale).ceilToDouble() + 3.0;
    final digitAdvance = 7.4 * textScale;
    final oldColWidth = (_oldDigits * digitAdvance + 11.0).ceilToDouble();
    final newColWidth = (_newDigits * digitAdvance + 11.0).ceilToDouble();
    final codeWidth = (_codeContentWidth * textScale).clamp(220.0, 4800.0);

    final addRailColor =
        t.isDark ? const Color(0xFF34D399) : const Color(0xFF10B981);
    final delRailColor =
        t.isDark ? const Color(0xFFF87171) : const Color(0xFFE5484D);

    final addRowBg = t.isDark
        ? const Color(0xFF34D399).withValues(alpha: 0.115)
        : const Color(0xFF10B981).withValues(alpha: 0.088);
    final delRowBg = t.isDark
        ? const Color(0xFFF87171).withValues(alpha: 0.12)
        : const Color(0xFFE5484D).withValues(alpha: 0.082);

    final addGutterBg = t.isDark
        ? const Color(0xFF34D399).withValues(alpha: 0.155)
        : const Color(0xFF10B981).withValues(alpha: 0.125);
    final delGutterBg = t.isDark
        ? const Color(0xFFF87171).withValues(alpha: 0.16)
        : const Color(0xFFE5484D).withValues(alpha: 0.115);

    final addTextFg =
        t.isDark ? const Color(0xFFA7F3D0) : const Color(0xFF0A5C3B);
    final delTextFg =
        t.isDark ? const Color(0xFFFECACA) : const Color(0xFF991B1B);
    final addGutterFg = t.isDark
        ? const Color(0xFF6EE7B7).withValues(alpha: 0.80)
        : const Color(0xFF0E744A).withValues(alpha: 0.82);
    final delGutterFg = t.isDark
        ? const Color(0xFFFCA5A5).withValues(alpha: 0.80)
        : const Color(0xFFB42318).withValues(alpha: 0.82);
    final ctxGutterFg = t.text3.withValues(alpha: t.isDark ? 0.52 : 0.58);

    final gutterDividerColor = highContrast
        ? t.sepStrong
        : useSolidSurface
            ? t.sep
            : (t.isDark
                ? Colors.white.withValues(alpha: isLiquid ? 0.048 : 0.072)
                : Colors.black.withValues(alpha: isLiquid ? 0.047 : 0.071));
    final innerGutterSepColor = highContrast
        ? t.sep
        : (t.isDark
            ? Colors.white.withValues(alpha: isLiquid ? 0.032 : 0.048)
            : Colors.black.withValues(alpha: isLiquid ? 0.031 : 0.051));
    final gutterBaseBg = t.isDark
        ? Colors.white.withValues(alpha: useSolidSurface ? 0.035 : 0.022)
        : Colors.black.withValues(alpha: useSolidSurface ? 0.031 : 0.020);

    final hunkBandBg = t.isDark
        ? const Color(0xFF38BDF8).withValues(alpha: isLiquid ? 0.072 : 0.09)
        : const Color(0xFF0284C7).withValues(alpha: isLiquid ? 0.044 : 0.056);
    final hunkBorderColor = highContrast
        ? t.sepStrong
        : (useSolidSurface
            ? t.sep
            : (t.isDark
                ? const Color(0xFF7DD3FC)
                    .withValues(alpha: isLiquid ? 0.08 : 0.12)
                : const Color(0xFF0284C7)
                    .withValues(alpha: isLiquid ? 0.07 : 0.11)));
    final hunkCapsuleTint = t.isDark
        ? const Color(0xFF38BDF8).withValues(alpha: useSolidSurface ? 0.20 : 0.15)
        : const Color(0xFFE0F2FE).withValues(alpha: useSolidSurface ? 0.96 : 0.86);
    final hunkAccentFg =
        t.isDark ? const Color(0xFF7DD3FC) : const Color(0xFF0369A1);

    // Pure neutral obsidian tonal well in dark mode; crisp clean paper-glass well in light mode.
    final wellSurface = useSolidSurface
        ? (t.isDark
            ? Color.lerp(t.cardSolid, Colors.black, 0.22)!
            : Color.alphaBlend(t.fill1, t.cardSolid))
        : (t.isDark
            ? const Color(0xFF111111).withValues(alpha: isLiquid ? 0.78 : 0.88)
            : Colors.white.withValues(alpha: isLiquid ? 0.72 : 0.84));
    final wellSide = highContrast
        ? BorderSide(color: t.sepStrong, width: 1.0)
        : BorderSide.none;

    Widget buildHunkBanner(_CkptParsedDiffLine hunk, {required bool isFirst}) {
      final rangeText = Text(
        hunk.hunkRange ?? hunk.text,
        textScaler: diffScaler,
        style: TextStyle(
          fontFamily: 'monospace',
          fontSize: 10.6,
          height: 1.25,
          fontWeight: FontWeight.w700,
          fontFeatures: _kTabularFeatures,
          letterSpacing: -0.1,
          color: hunkAccentFg,
        ),
      );
      return SelectionContainer.disabled(
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: hunkBandBg,
            border: isLiquid && !useSolidSurface
                ? null
                : Border(
                    top: isFirst
                        ? BorderSide.none
                        : BorderSide(
                            color: hunkBorderColor,
                            width: highContrast ? 1.0 : 0.5,
                          ),
                    bottom: BorderSide(
                      color: hunkBorderColor,
                      width: highContrast ? 1.0 : 0.5,
                    ),
                  ),
          ),
          child: Row(
            children: [
              if (useSolidSurface)
                DecoratedBox(
                  key: ValueKey('ckpt-diff-hunk-${hunk.hunkIndex}'),
                  decoration: ShapeDecoration(
                    color: Color.alphaBlend(hunkCapsuleTint, t.cardSolid),
                    shape: StadiumBorder(
                      side: highContrast
                          ? BorderSide(color: t.sepStrong, width: 1.0)
                          : BorderSide.none,
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 2.5,
                    ),
                    child: rangeText,
                  ),
                )
              else
                GrassBagFresnelGlassSurface(
                  key: ValueKey('ckpt-diff-hunk-${hunk.hunkIndex}'),
                  isPill: true,
                  elevated: false,
                  paintTopSheen: false,
                  tintColor: hunkCapsuleTint,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 2.5),
                  child: rangeText,
                ),
              if (hunk.hunkContext != null && hunk.hunkContext!.isNotEmpty) ...[
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    hunk.hunkContext!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textScaler: diffScaler,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.0,
                      height: 1.25,
                      fontWeight: FontWeight.w500,
                      color: t.text2.withValues(alpha: 0.84),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    Widget buildCodeBlock(List<_CkptParsedDiffLine> rows) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Pinned dual line-number gutter (2.5px semantic rail + old | new tabular digits)
          SelectionContainer.disabled(
            child: DecoratedBox(
              key: const ValueKey('ckpt-diff-dual-gutter'),
              decoration: BoxDecoration(
                color: gutterBaseBg,
                border: isLiquid && !useSolidSurface
                    ? null
                    : Border(
                        right: BorderSide(
                          color: gutterDividerColor,
                          width: highContrast ? 1.0 : 0.5,
                        ),
                      ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final row in rows)
                    SizedBox(
                      height: rowHeight,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: switch (row.kind) {
                            _CkptDiffLineKind.add => addGutterBg,
                            _CkptDiffLineKind.del => delGutterBg,
                            _ => Colors.transparent,
                          },
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Container(
                              width: 2.5,
                              color: switch (row.kind) {
                                _CkptDiffLineKind.add => addRailColor,
                                _CkptDiffLineKind.del => delRailColor,
                                _ => Colors.transparent,
                              },
                            ),
                            SizedBox(
                              width: oldColWidth,
                              child: Padding(
                                padding: const EdgeInsets.only(right: 5),
                                child: Align(
                                  alignment: Alignment.centerRight,
                                  child: Text(
                                    row.oldLine?.toString() ?? '',
                                    maxLines: 1,
                                    softWrap: false,
                                    textScaler: diffScaler,
                                    strutStyle: _kDiffStrut,
                                    style: TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: _kDiffFontSize,
                                      height: _kDiffLineHeight,
                                      fontFeatures: _kTabularFeatures,
                                      color: row.kind == _CkptDiffLineKind.del
                                          ? delGutterFg
                                          : ctxGutterFg,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            Container(width: 0.5, color: innerGutterSepColor),
                            SizedBox(
                              width: newColWidth,
                              child: Padding(
                                padding: const EdgeInsets.only(right: 6),
                                child: Align(
                                  alignment: Alignment.centerRight,
                                  child: Text(
                                    row.newLine?.toString() ?? '',
                                    maxLines: 1,
                                    softWrap: false,
                                    textScaler: diffScaler,
                                    strutStyle: _kDiffStrut,
                                    style: TextStyle(
                                      fontFamily: 'monospace',
                                      fontSize: _kDiffFontSize,
                                      height: _kDiffLineHeight,
                                      fontFeatures: _kTabularFeatures,
                                      color: row.kind == _CkptDiffLineKind.add
                                          ? addGutterFg
                                          : ctxGutterFg,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          // Smooth horizontal code viewport with pure alpha edge fade
          Expanded(
            child: LayoutBuilder(
              builder: (_, box) {
                final effectiveWidth = math.max(box.maxWidth, codeWidth);
                return _CheckpointHorizontalCodeScroller(
                  child: SizedBox(
                    width: effectiveWidth,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        for (final row in rows)
                          SizedBox(
                            height: rowHeight,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: switch (row.kind) {
                                  _CkptDiffLineKind.add => addRowBg,
                                  _CkptDiffLineKind.del => delRowBg,
                                  _ => Colors.transparent,
                                },
                              ),
                              child: Padding(
                                padding:
                                    const EdgeInsets.only(left: 7, right: 12),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.center,
                                  children: [
                                    if (row.kind != _CkptDiffLineKind.meta)
                                      SelectionContainer.disabled(
                                        child: SizedBox(
                                          width: 13.0 * textScale,
                                          child: Text(
                                            row.prefix,
                                            maxLines: 1,
                                            softWrap: false,
                                            textScaler: diffScaler,
                                            strutStyle: _kDiffStrut,
                                            style: TextStyle(
                                              fontFamily: 'monospace',
                                              fontSize: _kDiffFontSize,
                                              height: _kDiffLineHeight,
                                              fontWeight: FontWeight.w700,
                                              color: switch (row.kind) {
                                                _CkptDiffLineKind.add =>
                                                  addRailColor,
                                                _CkptDiffLineKind.del =>
                                                  delRailColor,
                                                _ => Colors.transparent,
                                              },
                                            ),
                                          ),
                                        ),
                                      ),
                                    Expanded(
                                      child: Text(
                                        row.text,
                                        maxLines: 1,
                                        softWrap: false,
                                        overflow: TextOverflow.visible,
                                        textScaler: diffScaler,
                                        strutStyle: _kDiffStrut,
                                        style: TextStyle(
                                          fontFamily: 'monospace',
                                          fontSize: _kDiffFontSize,
                                          height: _kDiffLineHeight,
                                          fontWeight: FontWeight.w400,
                                          color: switch (row.kind) {
                                            _CkptDiffLineKind.add => addTextFg,
                                            _CkptDiffLineKind.del => delTextFg,
                                            _CkptDiffLineKind.meta => t.text3,
                                            _ => t.codeFg,
                                          },
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      );
    }

    return RepaintBoundary(
      child: ClipRSuperellipse(
        borderRadius: BorderRadius.circular(15),
        child: DecoratedBox(
          key: const ValueKey('ckpt-diff-well-surface'),
          decoration: ShapeDecoration(
            color: wellSurface,
            shape: RoundedSuperellipseBorder(
              borderRadius: BorderRadius.circular(15),
              side: wellSide,
            ),
          ),
          child: SelectionArea(
            contextMenuBuilder: buildGrassBagSelectableContextMenu,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var sIdx = 0; sIdx < _sections.length; sIdx++)
                  if (_sections[sIdx].hunkLine != null)
                    buildHunkBanner(_sections[sIdx].hunkLine!,
                        isFirst: sIdx == 0)
                  else
                    buildCodeBlock(_sections[sIdx].codeRows),
                if (widget.truncatedNotice)
                  SelectionContainer.disabled(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 11,
                        vertical: 6.5,
                      ),
                      decoration: BoxDecoration(
                        color: t.isDark
                            ? Colors.white.withValues(alpha: 0.03)
                            : Colors.black.withValues(alpha: 0.024),
                        border: isLiquid && !useSolidSurface
                            ? null
                            : Border(
                                top: BorderSide(
                                  color: gutterDividerColor,
                                  width: highContrast ? 1.0 : 0.5,
                                ),
                              ),
                      ),
                      child: Text(
                        '差异内容较长，预览已按安全字节上限截断；勾选回滚仍会完整恢复原文件。',
                        style: TextStyle(
                          fontSize: 11.0,
                          fontWeight: FontWeight.w500,
                          color: t.text3,
                        ),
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

class _CheckpointHorizontalCodeScroller extends StatefulWidget {
  const _CheckpointHorizontalCodeScroller({required this.child});

  final Widget child;

  @override
  State<_CheckpointHorizontalCodeScroller> createState() =>
      _CheckpointHorizontalCodeScrollerState();
}

class _CheckpointHorizontalCodeScrollerState
    extends State<_CheckpointHorizontalCodeScroller> {
  final ScrollController _controller = ScrollController();
  bool _fadeStart = false;
  bool _fadeEnd = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_updateFades);
    WidgetsBinding.instance.addPostFrameCallback((_) => _updateFades());
  }

  @override
  void dispose() {
    _controller.removeListener(_updateFades);
    _controller.dispose();
    super.dispose();
  }

  void _updateFades() {
    if (!mounted || !_controller.hasClients) return;
    final pos = _controller.position;
    final start = pos.pixels > 2.0;
    final end = pos.maxScrollExtent - pos.pixels > 2.0;
    if (start != _fadeStart || end != _fadeEnd) {
      setState(() {
        _fadeStart = start;
        _fadeEnd = end;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return GrassBagEdgeFadeMask(
      fadeStart: _fadeStart,
      fadeEnd: _fadeEnd,
      fadeWidth: 20.0,
      child: NotificationListener<ScrollMetricsNotification>(
        onNotification: (_) {
          _updateFades();
          return false;
        },
        child: SingleChildScrollView(
          controller: _controller,
          scrollDirection: Axis.horizontal,
          physics: const BouncingScrollPhysics(),
          child: widget.child,
        ),
      ),
    );
  }
}
