import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityData;

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_theme.dart';
import '../common/feature_state_widgets.dart';

/// Signature for executing a cancellable workspace full-text search request.
///
/// Defaults to calling [AgentKernelClient.searchWorkspaceFiles] on the active live
/// client, and can be overridden in widget/unit tests for deterministic control.
typedef WorkspaceSearchExecutor = Future<WorkspaceSearchResult> Function({
  required String workspaceId,
  required String query,
  required bool regex,
  required bool caseSensitive,
  String? glob,
  int? maxResults,
  String? path,
  String? sessionId,
  required Future<void> cancelSignal,
});

/// Capability & connectivity gate states for workspace full-text search.
enum WorkspaceSearchAvailability {
  ready,
  kernelUnsupported,
  hostCapabilityUnsupported,
  directModeUnsupported,
  offline,
  noWorkspace,
}

/// Resolved workspace search scope with strict temporary-chat sandbox isolation.
@immutable
class WorkspaceSearchScope {
  const WorkspaceSearchScope({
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

/// Resolves the safe workspace search target from [state] without leaking across
/// inactive workspaces or escaping the temporary chat sandbox.
WorkspaceSearchScope resolveWorkspaceSearchScope(
  GrassBagAppState state, {
  bool Function(String? sessionId)? isEphemeralSession,
}) {
  final activeSid = state.activeSessionId;
  final isTemp = state.isTemporaryChat ||
      (isEphemeralSession != null && isEphemeralSession(activeSid));
  final sig =
      '${state.activeHostId}|${activeSid ?? ''}|${state.activeWorkspace}|$isTemp|${state.temporaryChatCwd ?? ''}';

  if (isTemp) {
    // Temporary chat isolation: NEVER fall back to non-temporary workspaces.
    if (activeSid != null &&
        activeSid.isNotEmpty &&
        !activeSid.startsWith('pending-session-')) {
      return WorkspaceSearchScope(
        scopeId: activeSid,
        sessionId: activeSid,
        isTemporary: true,
        scopeSignature: sig,
      );
    }
    final tempCwd = state.temporaryChatCwd?.trim() ?? '';
    return WorkspaceSearchScope(
      scopeId: tempCwd,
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
    return WorkspaceSearchScope(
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

  return WorkspaceSearchScope(
    scopeId: wsScope,
    sessionId: null,
    isTemporary: false,
    scopeSignature: sig,
  );
}

/// Evaluates whether full-text workspace search is currently supported based on
/// [AgentKernelPort.capabilities], live host capabilities, and connection state.
WorkspaceSearchAvailability resolveWorkspaceSearchAvailability(
  GrassBagAppState state, {
  required WorkspaceSearchScope scope,
  required bool hasLiveClient,
  required bool isVanillaDirect,
  bool hasCustomExecutor = false,
  bool runtimeEndpointUnsupported = false,
}) {
  if (!state.kernel.capabilities.workspaceSearch) {
    return WorkspaceSearchAvailability.kernelUnsupported;
  }
  if (state.connectionPhase != ConnectionPhase.connected ||
      (!hasLiveClient && !hasCustomExecutor)) {
    return WorkspaceSearchAvailability.offline;
  }
  if (state.activeHost.directMode || isVanillaDirect) {
    return WorkspaceSearchAvailability.directModeUnsupported;
  }
  if (runtimeEndpointUnsupported) {
    return WorkspaceSearchAvailability.hostCapabilityUnsupported;
  }
  final liveCaps = state.liveCapabilities;
  if (liveCaps != null) {
    if (liveCaps.rawCapabilities['workspaceSearch'] == false ||
        liveCaps.rawCapabilities['search'] == false) {
      return WorkspaceSearchAvailability.hostCapabilityUnsupported;
    }
    if ((liveCaps.domains.containsKey('search') && !liveCaps.hasDomain('search')) ||
        (liveCaps.domains.containsKey('files') && !liveCaps.hasDomain('files')) ||
        (liveCaps.domains.containsKey('workspace') &&
            !liveCaps.hasDomain('workspace'))) {
      return WorkspaceSearchAvailability.hostCapabilityUnsupported;
    }
  }
  if (scope.scopeId.isEmpty) {
    return WorkspaceSearchAvailability.noWorkspace;
  }
  return WorkspaceSearchAvailability.ready;
}

/// Grouped search matches belonging to a single workspace file.
@immutable
class WorkspaceSearchFileGroup {
  const WorkspaceSearchFileGroup({
    required this.path,
    required this.fileName,
    required this.dirPath,
    required this.matches,
  });

  final String path;
  final String fileName;
  final String dirPath;
  final List<WorkspaceSearchMatch> matches;
}

/// Groups flat [WorkspaceSearchMatch] records by normalized file path while
/// preserving server ordering.
List<WorkspaceSearchFileGroup> groupWorkspaceSearchMatches(
  List<WorkspaceSearchMatch> matches,
) {
  if (matches.isEmpty) return const [];
  final grouped = <String, List<WorkspaceSearchMatch>>{};
  for (final match in matches) {
    final key = match.path.trim().replaceAll('\\', '/');
    if (key.isEmpty) continue;
    grouped.putIfAbsent(key, () => <WorkspaceSearchMatch>[]).add(match);
  }
  return [
    for (final entry in grouped.entries)
      () {
        final slash = entry.key.lastIndexOf('/');
        final fileName = slash >= 0 ? entry.key.substring(slash + 1) : entry.key;
        final dirPath = slash > 0 ? entry.key.substring(0, slash) : '';
        return WorkspaceSearchFileGroup(
          path: entry.key,
          fileName: fileName.isEmpty ? entry.key : fileName,
          dirPath: dirPath,
          matches: List<WorkspaceSearchMatch>.unmodifiable(entry.value),
        );
      }(),
  ];
}

/// Half-open UTF-16 character range `[start, end)` within a formatted snippet.
@immutable
class WorkspaceHighlightSpan {
  const WorkspaceHighlightSpan(this.start, this.end);

  final int start;
  final int end;
}

/// Formatted single-line code snippet with clamped, non-overlapping highlight spans.
@immutable
class WorkspaceFormattedSnippet {
  const WorkspaceFormattedSnippet({
    required this.text,
    required this.highlights,
  });

  final String text;
  final List<WorkspaceHighlightSpan> highlights;
}

/// Expands tabs, trims redundant indentation, windows long lines around the first
/// match so keywords remain visible on 390pt mobile viewports, and returns clean
/// non-overlapping highlight ranges.
WorkspaceFormattedSnippet buildWorkspaceSearchSnippet(
  WorkspaceSearchMatch match, {
  required String query,
  required bool regex,
  required bool caseSensitive,
  int maxContextBeforeFirstMatch = 24,
}) {
  final raw = match.text.replaceAll('\r', '');
  if (raw.isEmpty) {
    return const WorkspaceFormattedSnippet(text: '', highlights: []);
  }

  // Expand tabs to 2 spaces while recording exact UTF-16 offset mapping.
  final buf = StringBuffer();
  final offsetMap = List<int>.filled(raw.length + 1, 0);
  var outPos = 0;
  for (var i = 0; i < raw.length; i++) {
    offsetMap[i] = outPos;
    if (raw.codeUnitAt(i) == 9) {
      buf.write('  ');
      outPos += 2;
    } else {
      buf.writeCharCode(raw.codeUnitAt(i));
      outPos += 1;
    }
  }
  offsetMap[raw.length] = outPos;
  final expanded = buf.toString();

  final rawSpans = <WorkspaceHighlightSpan>[];
  if (match.submatches.isNotEmpty) {
    for (final sub in match.submatches) {
      final rawStart = sub.start.clamp(0, raw.length);
      final rawEnd = sub.end.clamp(rawStart, raw.length);
      final s = offsetMap[rawStart];
      final e = offsetMap[rawEnd];
      if (e > s) {
        rawSpans.add(WorkspaceHighlightSpan(s, e));
      }
    }
  } else if (query.isNotEmpty) {
    if (regex) {
      try {
        final re = RegExp(query, caseSensitive: caseSensitive);
        for (final m in re.allMatches(expanded)) {
          if (m.end > m.start) {
            rawSpans.add(WorkspaceHighlightSpan(m.start, m.end));
          }
          if (rawSpans.length >= 16) break;
        }
      } catch (_) {}
    } else {
      final haystack = caseSensitive ? expanded : expanded.toLowerCase();
      final needle = caseSensitive ? query : query.toLowerCase();
      if (needle.isNotEmpty) {
        var idx = 0;
        while (idx <= haystack.length - needle.length && rawSpans.length < 16) {
          final hit = haystack.indexOf(needle, idx);
          if (hit < 0) break;
          rawSpans.add(WorkspaceHighlightSpan(hit, hit + needle.length));
          idx = hit + needle.length;
        }
      }
    }
  }

  // Sort and merge overlapping highlight spans.
  rawSpans.sort((a, b) => a.start.compareTo(b.start));
  final merged = <WorkspaceHighlightSpan>[];
  for (final span in rawSpans) {
    if (merged.isEmpty || span.start > merged.last.end) {
      merged.add(span);
    } else if (span.end > merged.last.end) {
      merged[merged.length - 1] = WorkspaceHighlightSpan(
        merged.last.start,
        span.end,
      );
    }
  }

  // Trim leading spaces without cutting into the first highlighted span.
  var trimLeading = 0;
  while (trimLeading < expanded.length && expanded.codeUnitAt(trimLeading) == 32) {
    trimLeading++;
  }
  if (merged.isNotEmpty && trimLeading > merged.first.start) {
    trimLeading = merged.first.start;
  }

  var sliceStart = trimLeading;
  var addLeadingEllipsis = false;
  if (merged.isNotEmpty &&
      merged.first.start - sliceStart > maxContextBeforeFirstMatch) {
    sliceStart = math.max(
      trimLeading,
      merged.first.start - (maxContextBeforeFirstMatch - 8),
    );
    addLeadingEllipsis = sliceStart > trimLeading;
  }

  final prefix = addLeadingEllipsis ? '…' : '';
  final visibleText = '$prefix${expanded.substring(sliceStart)}'.trimRight();
  final shift = prefix.length - sliceStart;
  final visibleHighlights = <WorkspaceHighlightSpan>[];
  for (final span in merged) {
    final s = (span.start + shift).clamp(prefix.length, visibleText.length);
    final e = (span.end + shift).clamp(s, visibleText.length);
    if (e > s) {
      visibleHighlights.add(WorkspaceHighlightSpan(s, e));
    }
  }

  return WorkspaceFormattedSnippet(
    text: visibleText,
    highlights: List<WorkspaceHighlightSpan>.unmodifiable(visibleHighlights),
  );
}

/// Mobile Pocket IDE workspace full-text code search pane with:
/// - Kernel capability & temporary-chat sandbox isolation gating
/// - Debounced search + immediate [Completer]-backed `cancelSignal` abort on new input/dispose
/// - Liquid Glass search capsule, `Aa` / `.*` / `Glob` toggles, grouped file cards,
///   U3-aligned `12.0 / 1.52 + StrutStyle` monospace line-number gutter, and keyword highlights
/// - Tap-to-jump callback passing exact [WorkspaceSearchMatch] (`path` + `line`) to preview
class WorkspaceSearchPane extends ConsumerStatefulWidget {
  const WorkspaceSearchPane({
    super.key,
    required this.onOpenMatch,
    this.searchExecutor,
    this.debounceDuration = const Duration(milliseconds: 250),
    this.refreshTick = 0,
    this.initialQuery = '',
    this.initialRegex = false,
    this.initialCaseSensitive = false,
    this.initialGlob = '',
    this.initialShowGlob = false,
    this.maxResults = 120,
    this.animateLoadingIndicator = true,
  });

  final ValueChanged<WorkspaceSearchMatch> onOpenMatch;
  final WorkspaceSearchExecutor? searchExecutor;
  final Duration debounceDuration;
  final int refreshTick;
  final String initialQuery;
  final bool initialRegex;
  final bool initialCaseSensitive;
  final String initialGlob;
  final bool initialShowGlob;
  final int maxResults;
  final bool animateLoadingIndicator;

  @override
  ConsumerState<WorkspaceSearchPane> createState() => _WorkspaceSearchPaneState();
}

class _WorkspaceSearchPaneState extends ConsumerState<WorkspaceSearchPane> {
  static const List<FontFeature> _kTabularFeatures = [
    FontFeature.tabularFigures(),
  ];

  late final TextEditingController _queryCtrl;
  late final TextEditingController _globCtrl;
  late bool _regex;
  late bool _caseSensitive;
  late bool _showGlob;

  Timer? _debounceTimer;
  Completer<void>? _activeCancelCompleter;
  int _searchSeq = 0;

  bool _loading = false;
  bool _runtimeEndpointUnsupported = false;
  String? _errorMessage;
  WorkspaceSearchResult? _result;
  List<WorkspaceSearchFileGroup> _groups = const [];
  final Set<String> _collapsedFilePaths = <String>{};
  String? _lastScopeSignature;
  bool? _lastIsTemporary;

  @override
  void initState() {
    super.initState();
    _queryCtrl = TextEditingController(text: widget.initialQuery);
    _globCtrl = TextEditingController(text: widget.initialGlob);
    _regex = widget.initialRegex;
    _caseSensitive = widget.initialCaseSensitive;
    _showGlob = widget.initialShowGlob || widget.initialGlob.trim().isNotEmpty;

    final initialState = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final scope = resolveWorkspaceSearchScope(
      initialState,
      isEphemeralSession: ctrl.isEphemeralSessionId,
    );
    _lastScopeSignature = scope.scopeSignature;
    _lastIsTemporary = scope.isTemporary;

    if (widget.initialQuery.trim().isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _triggerSearch(immediate: true);
        }
      });
    }
  }

  @override
  void didUpdateWidget(covariant WorkspaceSearchPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.refreshTick != widget.refreshTick &&
        _queryCtrl.text.trim().isNotEmpty) {
      _triggerSearch(immediate: true);
    }
  }

  @override
  void dispose() {
    _cancelInFlightSearch();
    _queryCtrl.dispose();
    _globCtrl.dispose();
    super.dispose();
  }

  void _cancelInFlightSearch() {
    _debounceTimer?.cancel();
    _debounceTimer = null;
    final completer = _activeCancelCompleter;
    _activeCancelCompleter = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  void _handleScopeTransition(WorkspaceSearchScope nextScope) {
    final prevSig = _lastScopeSignature;
    final prevTemp = _lastIsTemporary;
    if (prevSig == nextScope.scopeSignature) return;

    _lastScopeSignature = nextScope.scopeSignature;
    _lastIsTemporary = nextScope.isTemporary;

    // Abort in-flight work and clear previous workspace's results immediately so
    // results never leak across workspaces or across the temporary-chat boundary.
    _cancelInFlightSearch();
    _searchSeq++;
    final crossedTempBoundary =
        prevTemp != null && prevTemp != nextScope.isTemporary;
    if (crossedTempBoundary) {
      _queryCtrl.clear();
      _globCtrl.clear();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorMessage = null;
        _runtimeEndpointUnsupported = false;
        _result = null;
        _groups = const [];
        _collapsedFilePaths.clear();
      });
    });
  }

  void _onQueryChanged(String value) {
    _triggerSearch(immediate: false);
  }

  void _onGlobChanged(String value) {
    if (_queryCtrl.text.trim().isEmpty) {
      setState(() {});
      return;
    }
    _triggerSearch(immediate: false);
  }

  void _toggleCaseSensitive() {
    GrassBagHaptics.selection();
    setState(() => _caseSensitive = !_caseSensitive);
    if (_queryCtrl.text.trim().isNotEmpty) {
      _triggerSearch(immediate: true);
    }
  }

  void _toggleRegex() {
    GrassBagHaptics.selection();
    setState(() => _regex = !_regex);
    if (_queryCtrl.text.trim().isNotEmpty) {
      _triggerSearch(immediate: true);
    }
  }

  void _toggleGlobInput() {
    GrassBagHaptics.selection();
    setState(() => _showGlob = !_showGlob);
  }

  void _clearFiltersAndRescan() {
    GrassBagHaptics.selection();
    _globCtrl.clear();
    setState(() {
      _caseSensitive = false;
      _regex = false;
      _showGlob = false;
      _errorMessage = null;
    });
    if (_queryCtrl.text.trim().isNotEmpty) {
      _triggerSearch(immediate: true);
    }
  }

  void _triggerSearch({required bool immediate}) {
    _cancelInFlightSearch();
    final query = _queryCtrl.text.trim();
    if (query.isEmpty) {
      _searchSeq++;
      setState(() {
        _loading = false;
        _errorMessage = null;
        _result = null;
        _groups = const [];
        _collapsedFilePaths.clear();
      });
      return;
    }

    final state = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final scope = resolveWorkspaceSearchScope(
      state,
      isEphemeralSession: ctrl.isEphemeralSessionId,
    );
    final client = ctrl.liveClient;
    final availability = resolveWorkspaceSearchAvailability(
      state,
      scope: scope,
      hasLiveClient: client != null,
      isVanillaDirect: client?.isVanillaDirect ?? false,
      hasCustomExecutor: widget.searchExecutor != null,
      runtimeEndpointUnsupported: _runtimeEndpointUnsupported,
    );
    if (availability != WorkspaceSearchAvailability.ready) {
      setState(() {
        _loading = false;
        _errorMessage = null;
      });
      return;
    }

    if (immediate || widget.debounceDuration <= Duration.zero) {
      unawaited(_executeSearch(query: query, scope: scope));
    } else {
      _debounceTimer = Timer(widget.debounceDuration, () {
        if (!mounted) return;
        unawaited(_executeSearch(query: query, scope: scope));
      });
    }
  }

  Future<void> _executeSearch({
    required String query,
    required WorkspaceSearchScope scope,
  }) async {
    final ctrl = ref.read(appProvider.notifier);
    final client = ctrl.liveClient;
    final executor = widget.searchExecutor;
    if (executor == null && client == null) return;

    final seq = ++_searchSeq;
    final cancelCompleter = Completer<void>();
    _activeCancelCompleter = cancelCompleter;
    final expectedScope = scope.scopeSignature;
    final globText = _globCtrl.text.trim();

    if (mounted) {
      setState(() {
        _loading = true;
        _errorMessage = null;
      });
    }

    try {
      final result = executor != null
          ? await executor(
              workspaceId: scope.scopeId,
              query: query,
              regex: _regex,
              caseSensitive: _caseSensitive,
              glob: globText.isEmpty ? null : globText,
              maxResults: widget.maxResults,
              path: null,
              sessionId: scope.sessionId,
              cancelSignal: cancelCompleter.future,
            )
          : await client!.searchWorkspaceFiles(
              scope.scopeId,
              query: query,
              regex: _regex,
              caseSensitive: _caseSensitive,
              glob: globText.isEmpty ? null : globText,
              maxResults: widget.maxResults,
              sessionId: scope.sessionId,
              cancelSignal: cancelCompleter.future,
            );

      if (!mounted || seq != _searchSeq || cancelCompleter.isCompleted) {
        return;
      }
      final latestScope = resolveWorkspaceSearchScope(
        ref.read(appProvider),
        isEphemeralSession: ctrl.isEphemeralSessionId,
      );
      if (latestScope.scopeSignature != expectedScope) {
        return;
      }

      final groups = groupWorkspaceSearchMatches(result.matches);
      setState(() {
        _result = result;
        _groups = groups;
        _errorMessage = null;
        _collapsedFilePaths.removeWhere(
          (p) => !groups.any((g) => g.path == p),
        );
      });
    } catch (err) {
      if (!mounted || seq != _searchSeq || cancelCompleter.isCompleted) {
        return;
      }
      if (err is GbridgeException &&
          (err.isCancelled || err.code == 'gbridge/search_aborted')) {
        return;
      }
      if (err is GbridgeException &&
          (err.code == 'gbridge/endpoint_unsupported' || err.status == 501)) {
        setState(() {
          _runtimeEndpointUnsupported = true;
          _result = null;
          _groups = const [];
          _errorMessage = null;
        });
        return;
      }
      setState(() {
        _errorMessage = _formatSearchError(err);
      });
    } finally {
      if (identical(_activeCancelCompleter, cancelCompleter)) {
        _activeCancelCompleter = null;
      }
      if (mounted && seq == _searchSeq) {
        setState(() => _loading = false);
      }
    }
  }

  String _formatSearchError(Object err) {
    if (err is GbridgeException) {
      if (err.code == 'gbridge/invalid_regex') {
        return '正则表达式语法无效，请检查括号或转义符';
      }
      if (err.code == 'gbridge/invalid_glob') {
        return 'Glob 路径通配符格式无效，请检查筛选表达式';
      }
      if (err.message.trim().isNotEmpty) {
        return err.message.trim();
      }
    }
    return GrassBagController.formatReadableError(err);
  }

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final hasScopedTier = GrassBagGlassTierScope.maybeOf(context) != null;
    final rawTier = hasScopedTier
        ? ambientTier
        : resolveEffectiveGlassTier(context, state.glassTier);
    final effectiveTier =
        reduceTransparency ? GrassBagGlassTier.solid : rawTier;
    final client = ctrl.liveClient;
    final scope = resolveWorkspaceSearchScope(
      state,
      isEphemeralSession: ctrl.isEphemeralSessionId,
    );
    _handleScopeTransition(scope);

    final availability = resolveWorkspaceSearchAvailability(
      state,
      scope: scope,
      hasLiveClient: client != null,
      isVanillaDirect: client?.isVanillaDirect ?? false,
      hasCustomExecutor: widget.searchExecutor != null,
      runtimeEndpointUnsupported: _runtimeEndpointUnsupported,
    );

    if (availability != WorkspaceSearchAvailability.ready) {
      return _buildUnavailableState(
        context,
        availability: availability,
        state: state,
        ctrl: ctrl,
        t: t,
        tier: effectiveTier,
      );
    }

    final queryText = _queryCtrl.text.trim();
    final hasActiveFilter =
        _caseSensitive || _regex || _globCtrl.text.trim().isNotEmpty;

    return Column(
      key: const ValueKey('workspace-search-pane'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        // 1. Liquid Glass search capsule
        GrassBagGlassSearchBar(
          key: const ValueKey('workspace-search-input'),
          controller: _queryCtrl,
          placeholder: scope.isTemporary
              ? '搜索临时沙箱代码内容…'
              : '搜索工作区代码内容…',
          tier: effectiveTier,
          onChanged: _onQueryChanged,
          onSubmitted: (_) => _triggerSearch(immediate: true),
        ),
        const SizedBox(height: 8),

        // 2. Lightweight keycap filter toggles (Aa / .* / Glob) + sandbox pill
        Row(
          children: [
            _SearchFilterKeycap(
              key: const ValueKey('workspace-search-toggle-case'),
              label: 'Aa',
              tooltip: '区分大小写',
              active: _caseSensitive,
              monospace: true,
              onTap: _toggleCaseSensitive,
            ),
            const SizedBox(width: 6),
            _SearchFilterKeycap(
              key: const ValueKey('workspace-search-toggle-regex'),
              label: '.*',
              tooltip: '正则表达式',
              active: _regex,
              monospace: true,
              onTap: _toggleRegex,
            ),
            const SizedBox(width: 6),
            _SearchFilterKeycap(
              key: const ValueKey('workspace-search-toggle-glob'),
              label: 'Glob',
              tooltip: '按路径 Glob 筛选',
              icon: CupertinoIcons.line_horizontal_3_decrease,
              active: _showGlob || _globCtrl.text.trim().isNotEmpty,
              hasDot: _globCtrl.text.trim().isNotEmpty,
              onTap: _toggleGlobInput,
            ),
            const Spacer(),
            if (scope.isTemporary) ...[
              GrassBagFeatureStatusPill(
                key: const ValueKey('workspace-search-temp-badge'),
                label: '临时沙箱',
                icon: CupertinoIcons.lock_fill,
                tone: GrassBagFeatureStatusTone.primary,
                compact: true,
              ),
              if (_loading && _result != null) const SizedBox(width: 6),
            ],
            if (_loading && _result != null)
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: GrassBagActivityIndicator(
                  radius: 6.5,
                  color: t.primary,
                  animating: widget.animateLoadingIndicator,
                ),
              ),
          ],
        ),

        // 3. Collapsible Glob path filter well
        GrassBagMotion.resize(
          context,
          duration: const Duration(milliseconds: 180),
          alignment: Alignment.topCenter,
          child: (_showGlob || _globCtrl.text.trim().isNotEmpty)
              ? Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: _buildGlobFilterField(context, t, effectiveTier),
                )
              : const SizedBox.shrink(),
        ),

        // 4. Stats summary strip (match count, file count, truncated badge, duration)
        if (_result != null && _groups.isNotEmpty) ...[
          const SizedBox(height: 10),
          _buildResultSummaryStrip(context, _result!, t),
        ],

        // 5. Main body: native open-canvas spinner / frameless 70dp empty / grouped cards
        const SizedBox(height: 8),
        if (_loading && _result == null)
          _buildOpenCanvasLoadingState(t)
        else if (_errorMessage != null)
          GrassBagFeatureEmptyCard(
            key: const ValueKey('workspace-search-error-empty'),
            icon: CupertinoIcons.exclamationmark_triangle,
            title: '搜索未能完成',
            subtitle: _errorMessage,
            accentColor: t.warn,
            tier: effectiveTier,
            actionLabel: '重试搜索',
            actionIcon: CupertinoIcons.refresh,
            onAction: () => _triggerSearch(immediate: true),
          )
        else if (queryText.isEmpty)
          GrassBagFeatureEmptyCard(
            key: const ValueKey('workspace-search-idle-empty'),
            icon: CupertinoIcons.doc_text_search,
            title: scope.isTemporary ? '搜索临时沙箱代码' : '搜索工作区代码',
            subtitle: '输入关键词、符号名或正则表达式，支持 Glob 路径筛选与点击直跳行号',
            accentColor: t.primary,
            tier: effectiveTier,
          )
        else if (_result != null && _groups.isEmpty)
          GrassBagFeatureEmptyCard(
            key: const ValueKey('workspace-search-no-match-empty'),
            icon: CupertinoIcons.search,
            title: '未找到匹配代码',
            subtitle: hasActiveFilter
                ? '当前筛选未命中「$queryText」，可清除筛选或放宽规则'
                : '工作区中未找到包含「$queryText」的代码片段',
            accentColor: t.primary,
            tier: effectiveTier,
            actionLabel: hasActiveFilter ? '清除筛选条件' : null,
            actionIcon: hasActiveFilter ? CupertinoIcons.xmark_circle : null,
            onAction: hasActiveFilter ? _clearFiltersAndRescan : null,
          )
        else if (_groups.isNotEmpty)
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < _groups.length; i++) ...[
                if (i > 0) const SizedBox(height: 10),
                _SearchFileGroupCard(
                  group: _groups[i],
                  query: queryText,
                  regex: _regex,
                  caseSensitive: _caseSensitive,
                  collapsed: _collapsedFilePaths.contains(_groups[i].path),
                  onToggleCollapse: () {
                    GrassBagHaptics.selection();
                    setState(() {
                      final p = _groups[i].path;
                      if (!_collapsedFilePaths.remove(p)) {
                        _collapsedFilePaths.add(p);
                      }
                    });
                  },
                  onOpenMatch: (match) {
                    GrassBagHaptics.selection();
                    widget.onOpenMatch(match);
                  },
                ),
              ],
            ],
          ),
      ],
    );
  }

  Widget _buildGlobFilterField(
    BuildContext context,
    GrassBagTokens t,
    GrassBagGlassTier tier,
  ) {
    final hasGlob = _globCtrl.text.isNotEmpty;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final isSolid = tier == GrassBagGlassTier.solid;
    final useSolid = isSolid || reduceTransparency;
    final isLiquid = !useSolid && tier == GrassBagGlassTier.liquid;
    final fieldContent = Row(
        children: [
          Text(
            'GLOB',
            style: TextStyle(
              fontFamily: 'monospace',
              fontSize: 10.2,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.4,
              color: t.isDark ? t.primaryHi : t.primary,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: CupertinoTextField(
              controller: _globCtrl,
              onChanged: _onGlobChanged,
              onSubmitted: (_) => _triggerSearch(immediate: true),
              placeholder: '如 *.dart, app/lib/**, !test/**',
              placeholderStyle: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12.2,
                color: t.text3,
              ),
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12.2,
                color: t.text,
              ),
              cursorColor: t.primary,
              textInputAction: TextInputAction.search,
              decoration: null,
              padding: const EdgeInsets.symmetric(vertical: 7),
              contextMenuBuilder: buildGrassBagEditableContextMenu,
            ),
          ),
          if (hasGlob)
            GrassBagSpringTap(
              pressedScale: 0.88,
              enablePointerGlow: false,
              haptic: true,
              onTap: () {
                _globCtrl.clear();
                _onGlobChanged('');
              },
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Icon(
                  CupertinoIcons.clear_circled_solid,
                  size: 15,
                  color: t.text3,
                ),
              ),
            ),
        ],
      );
    if (useSolid || highContrast) {
      return Container(
        key: const ValueKey('workspace-search-glob-field'),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
        decoration: ShapeDecoration(
          color: t.isDark ? t.fill2 : t.fill1,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(13),
            side: highContrast
                ? BorderSide(color: t.sepStrong, width: 1.0)
                : BorderSide.none,
          ),
        ),
        child: fieldContent,
      );
    }
    final tint = t.isDark
        ? Colors.white.withValues(alpha: isLiquid ? 0.055 : 0.075)
        : Colors.white.withValues(alpha: isLiquid ? 0.58 : 0.70);
    return GrassBagFresnelGlassSurface(
      key: const ValueKey('workspace-search-glob-field'),
      borderRadius: 13,
      elevated: false,
      innerWell: true,
      paintTopSheen: false,
      tintColor: tint,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      child: fieldContent,
    );
  }

  Widget _buildResultSummaryStrip(
    BuildContext context,
    WorkspaceSearchResult result,
    GrassBagTokens t,
  ) {
    final totalLabel = result.truncated
        ? '${result.totalMatches}+ 处命中'
        : '${result.totalMatches} 处命中';
    return Padding(
      key: const ValueKey('workspace-search-summary-strip'),
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Row(
        children: [
          Expanded(
            child: Text(
              '$totalLabel · ${_groups.length} 个文件',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 11.8,
                fontWeight: FontWeight.w600,
                fontFeatures: _kTabularFeatures,
                color: t.text2,
              ),
            ),
          ),
          if (result.truncated) ...[
            const SizedBox(width: 6),
            const GrassBagFeatureStatusPill(
              key: ValueKey('workspace-search-truncated-badge'),
              label: '已截断',
              icon: CupertinoIcons.exclamationmark_triangle_fill,
              tone: GrassBagFeatureStatusTone.warning,
              compact: true,
            ),
          ],
          const SizedBox(width: 6),
          GrassBagFeatureStatusPill(
            key: const ValueKey('workspace-search-duration-badge'),
            label: '${result.durationMs} ms',
            tone: GrassBagFeatureStatusTone.neutral,
            compact: true,
          ),
        ],
      ),
    );
  }

  Widget _buildOpenCanvasLoadingState(GrassBagTokens t) {
    final spinnerColor = t.text2.withValues(alpha: t.isDark ? 0.86 : 0.72);
    return Semantics(
      key: const ValueKey('workspace-search-loading'),
      label: '正在搜索工作区代码',
      liveRegion: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 46),
        child: Center(
          child: GrassBagActivityIndicator(
            radius: 13.0,
            color: spinnerColor,
            animating: widget.animateLoadingIndicator,
          ),
        ),
      ),
    );
  }

  Widget _buildUnavailableState(
    BuildContext context, {
    required WorkspaceSearchAvailability availability,
    required GrassBagAppState state,
    required GrassBagController ctrl,
    required GrassBagTokens t,
    required GrassBagGlassTier tier,
  }) {
    final kernelName = state.kernel.descriptor.effectiveShortName;
    return switch (availability) {
      WorkspaceSearchAvailability.kernelUnsupported => GrassBagFeatureEmptyCard(
          key: const ValueKey('workspace-search-kernel-unsupported'),
          icon: CupertinoIcons.doc_text_search,
          title: '当前内核暂不支持全文搜索',
          subtitle: '$kernelName 运行时未声明工作区内容搜索能力，切换至支持全文检索的主机后可用',
          accentColor: t.text3,
          tier: tier,
        ),
      WorkspaceSearchAvailability.directModeUnsupported =>
        GrassBagFeatureEmptyCard(
          key: const ValueKey('workspace-search-direct-unsupported'),
          icon: CupertinoIcons.link,
          title: '直连模式暂不支持全文搜索',
          subtitle: '工作区代码全文检索需要连接启用桥接服务的 $kernelName 主机',
          accentColor: t.warn,
          tier: tier,
        ),
      WorkspaceSearchAvailability.hostCapabilityUnsupported =>
        GrassBagFeatureEmptyCard(
          key: const ValueKey('workspace-search-host-unsupported'),
          icon: CupertinoIcons.slash_circle,
          title: '当前主机未开放搜索接口',
          subtitle: '请升级主机桥接服务或确认文件检索能力已开启后重试',
          accentColor: t.warn,
          tier: tier,
          actionLabel: '重新探测主机',
          actionIcon: CupertinoIcons.refresh,
          onAction: () => unawaited(ctrl.probeAndRefreshHost(state.activeHostId)),
        ),
      WorkspaceSearchAvailability.offline => GrassBagFeatureEmptyCard(
          key: const ValueKey('workspace-search-offline'),
          icon: CupertinoIcons.wifi_exclamationmark,
          title: '尚未连接到 $kernelName 主机',
          subtitle: '连接在线主机后即可全文搜索工作区代码并直跳对应行号',
          accentColor: t.warn,
          tier: tier,
          actionLabel: '重新探测主机',
          actionIcon: CupertinoIcons.refresh,
          onAction: () => unawaited(ctrl.probeAndRefreshHost(state.activeHostId)),
        ),
      WorkspaceSearchAvailability.noWorkspace => GrassBagFeatureEmptyCard(
          key: const ValueKey('workspace-search-no-workspace'),
          icon: CupertinoIcons.folder,
          title: state.isTemporaryChat ? '临时沙箱尚未就绪' : '暂未绑定工作区目录',
          subtitle: state.isTemporaryChat
              ? '发送首条消息初始化临时沙箱后即可检索沙箱内代码'
              : '选择一个工作区目录后即可全文检索代码内容',
          accentColor: t.primary,
          tier: tier,
        ),
      WorkspaceSearchAvailability.ready => const SizedBox.shrink(),
    };
  }
}

/// Compact Liquid Glass keycap toggle button (`Aa` / `.*` / `Glob`) aligned with
/// Command Palette & U3 terminal keycap tactility.
class _SearchFilterKeycap extends StatelessWidget {
  const _SearchFilterKeycap({
    super.key,
    required this.label,
    required this.tooltip,
    required this.active,
    required this.onTap,
    this.icon,
    this.monospace = false,
    this.hasDot = false,
  });

  final String label;
  final String tooltip;
  final bool active;
  final VoidCallback onTap;
  final IconData? icon;
  final bool monospace;
  final bool hasDot;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final useSolid = isSolid || reduceTransparency;
    final isLiquid = !useSolid && ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final activeTint = useSolid
        ? (t.isDark
            ? t.primary.withValues(alpha: 0.24)
            : t.primarySoft)
        : (t.isDark
            ? Color.lerp(Colors.white, t.primary, 0.38)!
                .withValues(alpha: isLiquid ? 0.20 : 0.24)
            : Color.lerp(Colors.white, t.primary, 0.14)!
                .withValues(alpha: isLiquid ? 0.84 : 0.92));
    final idleTint = useSolid
        ? (t.isDark ? t.fill2 : t.fill1)
        : (t.isDark
            ? Colors.white.withValues(alpha: isLiquid ? 0.068 : 0.09)
            : Colors.white.withValues(alpha: isLiquid ? 0.64 : 0.78));
    final fg = active ? (t.isDark ? t.primaryHi : t.primary) : t.text2;
    final keycapContent = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[
          Icon(icon, size: 12, color: fg),
          const SizedBox(width: 4),
        ],
        Text(
          label,
          style: TextStyle(
            fontFamily: monospace ? 'monospace' : null,
            fontSize: monospace ? 12.0 : 11.8,
            fontWeight: active ? FontWeight.w700 : FontWeight.w600,
            letterSpacing: monospace ? -0.1 : -0.05,
            color: fg,
          ),
        ),
        if (hasDot) ...[
          const SizedBox(width: 5),
          Container(
            width: 5.5,
            height: 5.5,
            decoration: BoxDecoration(
              color: t.isDark ? t.primaryHi : t.primary,
              shape: BoxShape.circle,
            ),
          ),
        ],
      ],
    );

    return Tooltip(
      message: tooltip,
      excludeFromSemantics: true,
      child: Semantics(
        button: true,
        toggled: active,
        label: tooltip,
        child: GrassBagSpringTap(
          pressedScale: 0.94,
          enablePointerGlow: false,
          haptic: false,
          onTap: onTap,
          child: (useSolid || highContrast)
              ? Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 5.5),
                  decoration: ShapeDecoration(
                    color: active ? activeTint : idleTint,
                    shape: StadiumBorder(
                      side: highContrast
                          ? BorderSide(
                              color: active ? t.primary : t.sepStrong,
                              width: 1.0,
                            )
                          : BorderSide.none,
                    ),
                  ),
                  child: keycapContent,
                )
              : GrassBagFresnelGlassSurface(
                  isPill: true,
                  elevated: false,
                  innerWell: !active,
                  interactive: true,
                  paintTopSheen: active && isLiquid,
                  tintColor: active ? activeTint : idleTint,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 5.5),
                  child: keycapContent,
                ),
        ),
      ),
    );
  }
}

/// Translucent Liquid Glass grouped file card containing U3-aligned monospace
/// line-number gutter rows and soft rounded keyword highlight capsules.
class _SearchFileGroupCard extends StatelessWidget {
  const _SearchFileGroupCard({
    required this.group,
    required this.query,
    required this.regex,
    required this.caseSensitive,
    required this.collapsed,
    required this.onToggleCollapse,
    required this.onOpenMatch,
  });

  final WorkspaceSearchFileGroup group;
  final String query;
  final bool regex;
  final bool caseSensitive;
  final bool collapsed;
  final VoidCallback onToggleCollapse;
  final ValueChanged<WorkspaceSearchMatch> onOpenMatch;

  static const double _kCodeFontSize = 12.0;
  static const double _kCodeLineHeight = 1.52;
  static const StrutStyle _kCodeStrut = StrutStyle(
    fontFamily: 'monospace',
    fontSize: _kCodeFontSize,
    height: _kCodeLineHeight,
    forceStrutHeight: true,
  );
  static const List<FontFeature> _kTabularFeatures = [
    FontFeature.tabularFigures(),
  ];

  (IconData, Color) _resolveFileIcon(String fileName, GrassBagTokens t) {
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.dart')) {
      return (CupertinoIcons.chevron_left_slash_chevron_right, t.primary);
    }
    if (lower.endsWith('.ts') ||
        lower.endsWith('.tsx') ||
        lower.endsWith('.js') ||
        lower.endsWith('.mjs')) {
      return (CupertinoIcons.chevron_left_slash_chevron_right, t.warn);
    }
    if (lower.endsWith('.json') ||
        lower.endsWith('.yaml') ||
        lower.endsWith('.yml')) {
      return (CupertinoIcons.doc_plaintext, t.dusk);
    }
    if (lower.endsWith('.md')) {
      return (CupertinoIcons.doc_text, t.ok);
    }
    return (CupertinoIcons.doc, t.text2);
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final ambientTier = resolveAmbientGlassTier(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final useSolid = isSolid || reduceTransparency;
    final isLiquid = !useSolid && ambientTier == GrassBagGlassTier.liquid;
    final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
    final textScale = MediaQuery.textScalerOf(context).scale(1.0).clamp(1.0, 1.8);
    final (fileIcon, fileIconColor) = _resolveFileIcon(group.fileName, t);

    var maxLine = 9;
    for (final m in group.matches) {
      if (m.line > maxLine) maxLine = m.line;
    }
    final digits = math.max(2, maxLine.toString().length);
    final gutterWidth = (digits * 7.9 * textScale + 15.0).ceilToDouble();

    final cardTint = useSolid
        ? t.cardSolid
        : (t.isDark
            ? Colors.white.withValues(alpha: isLiquid ? 0.062 : 0.082)
            : Colors.white.withValues(alpha: isLiquid ? 0.72 : 0.84));
    final headerBg = useSolid
        ? (t.isDark
            ? Color.lerp(t.cardSolid, Colors.white, 0.045)!
            : Color.lerp(t.cardSolid, Colors.black, 0.035)!)
        : (t.isDark
            ? Colors.white.withValues(alpha: isLiquid ? 0.026 : 0.036)
            : Colors.black.withValues(alpha: isLiquid ? 0.028 : 0.042));
    final gutterBg = useSolid
        ? (t.isDark
            ? Color.lerp(t.cardSolid, Colors.white, 0.030)!
            : Color.lerp(t.cardSolid, Colors.black, 0.025)!)
        : (t.isDark
            ? Colors.white.withValues(alpha: isLiquid ? 0.020 : 0.028)
            : Colors.black.withValues(alpha: isLiquid ? 0.020 : 0.032));
    final dividerColor = highContrast
        ? t.sepStrong
        : useSolid
            ? t.sep
            : (t.isDark
                ? Colors.white.withValues(alpha: isLiquid ? 0.05 : 0.072)
                : Colors.black.withValues(alpha: isLiquid ? 0.048 : 0.072));
    final dividerWidth = highContrast ? 1.0 : 0.5;
    final showSectionRule = highContrast || !isLiquid;
    final countPillTint = useSolid
        ? (t.isDark ? t.fill2 : t.fill1)
        : (t.isDark
            ? Colors.white.withValues(alpha: isLiquid ? 0.08 : 0.10)
            : t.primary.withValues(alpha: isLiquid ? 0.075 : 0.095));

    final cardContent = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            // File header bar
            GrassBagSpringTap(
              pressedScale: 0.99,
              enablePointerGlow: false,
              haptic: false,
              onTap: onToggleCollapse,
              child: Container(
                padding: const EdgeInsets.fromLTRB(12, 9, 10, 9),
                decoration: BoxDecoration(
                  color: headerBg,
                  border: collapsed || !showSectionRule
                      ? null
                      : Border(
                          bottom: BorderSide(
                            color: dividerColor,
                            width: dividerWidth,
                          ),
                        ),
                ),
                child: Row(
                  children: [
                    Icon(fileIcon, size: 14.5, color: fileIconColor),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            group.fileName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.0,
                              fontWeight: FontWeight.w600,
                              letterSpacing: -0.15,
                              color: t.text,
                            ),
                          ),
                          if (group.dirPath.isNotEmpty)
                            Text(
                              group.dirPath,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 10.6,
                                color: t.text3,
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (useSolid || highContrast)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7.5,
                          vertical: 2,
                        ),
                        decoration: ShapeDecoration(
                          color: countPillTint,
                          shape: StadiumBorder(
                            side: highContrast
                                ? BorderSide(color: t.sepStrong, width: 1.0)
                                : BorderSide.none,
                          ),
                        ),
                        child: Text(
                          '${group.matches.length}',
                          style: TextStyle(
                            fontSize: 10.8,
                            fontWeight: FontWeight.w700,
                            fontFeatures: _kTabularFeatures,
                            color: t.isDark ? t.primaryHi : t.primary,
                          ),
                        ),
                      )
                    else
                      GrassBagFresnelGlassSurface(
                        isPill: true,
                        innerWell: true,
                        tintColor: countPillTint,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7.5,
                          vertical: 2,
                        ),
                        child: Text(
                          '${group.matches.length}',
                          style: TextStyle(
                            fontSize: 10.8,
                            fontWeight: FontWeight.w700,
                            fontFeatures: _kTabularFeatures,
                            color: t.isDark ? t.primaryHi : t.primary,
                          ),
                        ),
                      ),
                    const SizedBox(width: 6),
                    Icon(
                      collapsed
                          ? CupertinoIcons.chevron_right
                          : CupertinoIcons.chevron_down,
                      size: 12,
                      color: t.text3,
                    ),
                  ],
                ),
              ),
            ),

            // Match rows with pinned monospace line-number gutter
            if (!collapsed)
              for (var i = 0; i < group.matches.length; i++) ...[
                if (i > 0)
                  Divider(
                    height: dividerWidth,
                    thickness: dividerWidth,
                    color: dividerColor,
                  ),
                _buildMatchRow(
                  context,
                  match: group.matches[i],
                  gutterWidth: gutterWidth,
                  gutterBg: gutterBg,
                  dividerColor: dividerColor,
                  dividerWidth: dividerWidth,
                  showGutterRule: showSectionRule,
                  ambientTier: ambientTier,
                  highContrast: highContrast,
                  t: t,
                ),
              ],
          ],
    );

    if (useSolid || highContrast) {
      return Container(
        key: ValueKey('workspace-search-group-${group.path}'),
        clipBehavior: Clip.antiAlias,
        decoration: ShapeDecoration(
          color: cardTint,
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(18),
            side: highContrast
                ? BorderSide(color: t.sepStrong, width: 1.0)
                : BorderSide(color: t.sep, width: 0.5),
          ),
        ),
        child: cardContent,
      );
    }

    return GrassBagFresnelGlassSurface(
      key: ValueKey('workspace-search-group-${group.path}'),
      borderRadius: 18,
      elevated: false,
      paintTopSheen: false,
      clipBehavior: Clip.antiAlias,
      tintColor: cardTint,
      padding: EdgeInsets.zero,
      child: cardContent,
    );
  }

  Widget _buildMatchRow(
    BuildContext context, {
    required WorkspaceSearchMatch match,
    required double gutterWidth,
    required Color gutterBg,
    required Color dividerColor,
    required double dividerWidth,
    required bool showGutterRule,
    required GrassBagGlassTier ambientTier,
    required bool highContrast,
    required GrassBagTokens t,
  }) {
    final snippet = buildWorkspaceSearchSnippet(
      match,
      query: query,
      regex: regex,
      caseSensitive: caseSensitive,
    );
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final isSolid = ambientTier == GrassBagGlassTier.solid;
    final useSolid = isSolid || reduceTransparency;
    final isLiquid = !useSolid && ambientTier == GrassBagGlassTier.liquid;
    final codeFg = t.isDark
        ? Colors.white.withValues(alpha: 0.88)
        : t.text.withValues(alpha: 0.90);
    final gutterFg = t.isDark
        ? t.primaryHi.withValues(alpha: 0.72)
        : t.primary.withValues(alpha: 0.74);
    final highlightBg = t.isDark
        ? t.primaryHi.withValues(
            alpha: isLiquid ? 0.22 : (useSolid ? 0.28 : 0.25),
          )
        : t.primary.withValues(
            alpha: isLiquid ? 0.13 : (useSolid ? 0.18 : 0.15),
          );
    final highlightFg = t.isDark ? const Color(0xFFE0F4FF) : t.primary;

    final baseStyle = TextStyle(
      fontFamily: 'monospace',
      fontSize: _kCodeFontSize,
      height: _kCodeLineHeight,
      color: codeFg,
    );

    final spans = <InlineSpan>[];
    var cursor = 0;
    for (final span in snippet.highlights) {
      if (span.start > cursor) {
        spans.add(
          TextSpan(
            text: snippet.text.substring(cursor, span.start),
            style: baseStyle,
          ),
        );
      }
      final matchedText = snippet.text.substring(span.start, span.end);
      spans.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 3.5, vertical: 0.5),
            decoration: BoxDecoration(
              color: highlightBg,
              borderRadius: BorderRadius.circular(5.0),
              border: highContrast
                  ? Border.all(color: t.primary, width: 1.0)
                  : null,
            ),
            child: Text(
              matchedText,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: _kCodeFontSize,
                height: 1.25,
                fontWeight: FontWeight.w700,
                color: highlightFg,
              ),
            ),
          ),
        ),
      );
      cursor = span.end;
    }
    if (cursor < snippet.text.length) {
      spans.add(
        TextSpan(
          text: snippet.text.substring(cursor),
          style: baseStyle,
        ),
      );
    }
    if (spans.isEmpty) {
      spans.add(TextSpan(text: snippet.text, style: baseStyle));
    }

    return Semantics(
      button: true,
      label: '${group.fileName} 第 ${match.line} 行：${snippet.text}',
      child: GrassBagSpringTap(
        key: ValueKey('workspace-search-match-${match.path}:${match.line}'),
        pressedScale: 0.99,
        enablePointerGlow: false,
        haptic: false,
        onTap: () => onOpenMatch(match),
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Monospace tabular line-number gutter (aligned with U3 12.0 / 1.52 spec)
              Container(
                width: gutterWidth,
                alignment: Alignment.topRight,
                padding: const EdgeInsets.fromLTRB(6, 6.5, 7, 6.5),
                decoration: BoxDecoration(
                  color: gutterBg,
                  border: showGutterRule
                      ? Border(
                          right: BorderSide(
                            color: dividerColor,
                            width: dividerWidth,
                          ),
                        )
                      : null,
                ),
                child: Text(
                  '${match.line}',
                  key: ValueKey('search-gutter-line-${match.line}'),
                  maxLines: 1,
                  strutStyle: _kCodeStrut,
                  style: TextStyle(
                    fontFamily: 'monospace',
                    fontSize: _kCodeFontSize,
                    height: _kCodeLineHeight,
                    fontWeight: FontWeight.w600,
                    fontFeatures: _kTabularFeatures,
                    color: gutterFg,
                  ),
                ),
              ),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(9, 6.5, 6, 6.5),
                  child: Text.rich(
                    TextSpan(children: spans),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    strutStyle: _kCodeStrut,
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Center(
                  child: Icon(
                    CupertinoIcons.chevron_right,
                    size: 11,
                    color: t.text3.withValues(alpha: 0.55),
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
