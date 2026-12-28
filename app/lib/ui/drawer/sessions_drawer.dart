import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui show ImageFilter, TileMode;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import '../../state/app_state.dart';
import '../../theme/grassbag_glass.dart';
import '../../theme/grassbag_mascot.dart';
import '../../theme/grassbag_theme.dart';
import '../../ui_adapter/ui_adapter.dart';
import '../common/android_runtime_action.dart';
import '../common/grassbag_page_transitions.dart';
import '../common/grassbag_sheets.dart';
import '../common/pending_inbox_sheet.dart';

/// Read-only diagnostics snapshot for verifying drawer memoization cache hits
/// without changing runtime layout or widget constructor signatures.
@visibleForTesting
class SessionsSidebarCacheMetrics {
  int scopedCounterRebuilds = 0;
  int baseFilterAndBranchRebuilds = 0;
  int branchGroupingRebuilds = 0;
  int flatListRebuilds = 0;

  void reset() {
    scopedCounterRebuilds = 0;
    baseFilterAndBranchRebuilds = 0;
    branchGroupingRebuilds = 0;
    flatListRebuilds = 0;
  }
}

typedef _BranchBadgeMeta = ({
  String rootId,
  int count,
  bool expanded,
  String? originTag,
  bool siblingPending,
  bool siblingRunning,
  bool siblingUnread,
  Set<String> familyIds,
});

const double _kHostCardHorizontalPadding = 6.0;
const double _kSwipeActionVerticalInset = 2.0;

/// Refined `dsh-Go × iPadOS` Left Sidebar (Phone: rounded frosted drawer · Tablet: full-height flush sidebar).
class SessionsSidebar extends ConsumerStatefulWidget {
  const SessionsSidebar({
    super.key,
    required this.isTabletDocked,
    this.dockedWidth = 280.0,
    this.reserveLeadingToggleSpace = false,
    this.onCloseDrawer,
    this.backHandlerNotifier,
    required this.onOpenTerminal,
    required this.onOpenFeatures,
    required this.onOpenSettings,
    required this.onOpenHostsSettings,
  });

  /// Optional testing hook to observe cache recomputation counts without
  /// altering any runtime widget tree or constructor arguments.
  @visibleForTesting
  static SessionsSidebarCacheMetrics? debugCacheMetrics;

  final bool isTabletDocked;
  final double dockedWidth;
  final bool reserveLeadingToggleSpace;
  final VoidCallback? onCloseDrawer;
  final ValueNotifier<bool Function()?>? backHandlerNotifier;
  final VoidCallback onOpenTerminal;
  final VoidCallback onOpenFeatures;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenHostsSettings;

  /// Smoothly closes any currently swiped-open conversation row tray.
  static bool dismissOpenRowSwipe({bool snap = false}) =>
      _SessionListRowState.closeAnyOpenSwipe(snap: snap);

  @override
  ConsumerState<SessionsSidebar> createState() => _SessionsSidebarState();
}

class _SessionsSidebarState extends ConsumerState<SessionsSidebar> {
  static final Map<String, Set<String>> _persistedCollapsedByHost = <String, Set<String>>{};

  late final TextEditingController _searchCtrl;
  final ScrollController _listScrollCtrl = ScrollController();
  final ValueNotifier<bool> _searchFocused = ValueNotifier<bool>(false);
  bool _multiSelectMode = false;
  final Set<String> _selectedIds = {};
  final Set<String> _collapsedGroups = {};
  final Set<String> _expandedBranchRoots = {};
  Set<String>? _collapsedBeforeMultiSelect;
  String? _lastAutoExpandedSessionId;
  int _collapsedGroupsVersion = 0;
  int _expandedBranchRootsVersion = 0;
  String? _lastHostId;

  // Monotonic guards against cross-host / temp-chat exit / stale modal races.
  int _hostSwitchGen = 0;
  int _drawerActionGen = 0;
  bool _pendingTempExitDialog = false;

  // Stage 0 cache: workspace-scoped filter pill counters (independent of activeSessionId).
  List<ChatSessionItem>? _scopedCacheSessions;
  List<WorkspaceItem>? _scopedCacheWorkspaces;
  String? _scopedCacheWsFilter;
  WorkspaceItem? _cachedChipWsItem;
  int _cachedScopedRunningCount = 0;
  int _cachedScopedPendingCount = 0;
  int _cachedScopedUnreadCount = 0;
  bool _cachedScopedHasPending = false;
  int _cachedCrossWorkspacePendingCount = 0;

  // Stage 1 cache: filtered & sorted base list + O(N + B) branch family index
  // (completely independent of activeSessionId, groupMode, and collapse state!).
  List<ChatSessionItem>? _cacheSessions;
  List<WorkspaceItem>? _cacheWorkspaces;
  Map<String, SessionBranchNode>? _cacheSessionBranches;
  String? _cacheWsFilter;
  String? _cacheSearchQuery;
  String _cacheSearchQueryTrimmed = '';
  Map<String, String>? _cacheSearchSnippets;
  SessionFilter? _cacheFilter;
  bool? _cacheMultiSelect;
  int _baseStageVersion = 0;
  List<ChatSessionItem> _cachedMatchedSorted = const [];
  Map<String, List<ChatSessionItem>> _cachedMultiMemberFamilies = const {};
  Map<String, String> _cachedSessionToFamilyRoot = const {};
  Map<String, String> _cachedDefaultRepByFamilyRoot = const {};

  // Stage 2 cache: branch badges & grouped sections
  // (only depends on Stage 1 + groupMode + expanded branches + non-default collapsed-branch active override).
  int _groupCacheBaseVer = -1;
  SessionGroupMode? _cacheGroupMode;
  int _cacheExpandedBranchVer = -1;
  String? _cacheCollapsedBranchActiveOverride;
  int _groupStageVersion = 0;
  Map<String, _BranchBadgeMeta> _cachedBranchBadgeBySessionId = const {};
  List<_SidebarGroupSection> _cachedSections = const [];
  Map<String, String> _cachedGroupKeyBySessionId = const {};
  int _cachedUngroupedWithCwdCount = 0;

  // Stage 3 cache: flattened sliver list & visible session IDs
  // (only depends on Stage 2 + collapsed groups + whether search forces expansion).
  int _flatCacheGroupStageVer = -1;
  int _flatCacheCollapsedVer = -1;
  bool? _flatCacheSearchActive;
  List<Object> _cachedFlatItems = const [];
  Set<String> _cachedVisibleSessionIds = const <String>{};

  static String _normalizeDirPath(String path) {
    final trimmed = path.trim();
    if (trimmed.length > 1 && trimmed.endsWith('/')) {
      return trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed;
  }

  static String _basenamePath(String path) {
    final clean = _normalizeDirPath(path);
    final idx = clean.lastIndexOf('/');
    return idx >= 0 && idx < clean.length - 1 ? clean.substring(idx + 1) : clean;
  }

  static bool _sessionMatchesWorkspaceFilter(
    ChatSessionItem s,
    String wsFilter,
    String normWsFilter,
    WorkspaceItem? filterWsItem,
    String normFilterItemPath,
  ) {
    if (wsFilter.isEmpty) return true;
    final normCwd = (s.cwd != null && s.cwd!.isNotEmpty) ? _normalizeDirPath(s.cwd!) : '';
    return (filterWsItem != null &&
            (s.workspaceId == filterWsItem.id ||
                s.workspaceName == filterWsItem.name ||
                (normFilterItemPath.isNotEmpty && normCwd == normFilterItemPath))) ||
        s.workspaceId == wsFilter ||
        s.workspaceName == wsFilter ||
        (normCwd.isNotEmpty && normCwd == normWsFilter) ||
        (normCwd.isNotEmpty && _basenamePath(normCwd) == wsFilter);
  }

  static WorkspaceItem? _findWorkspaceForFilter(
    List<WorkspaceItem> workspaces,
    String wsFilter,
    String normWsFilter,
  ) {
    if (wsFilter.isEmpty) return null;
    for (final w in workspaces) {
      if (w.id == wsFilter ||
          w.name == wsFilter ||
          w.path == wsFilter ||
          (w.path.isNotEmpty && _normalizeDirPath(w.path) == normWsFilter)) {
        return w;
      }
    }
    return null;
  }

  void _ensureScopedCounters({
    required List<ChatSessionItem> sessions,
    required List<WorkspaceItem> workspaces,
    required String? sidebarWorkspaceFilter,
  }) {
    if (identical(_scopedCacheSessions, sessions) &&
        identical(_scopedCacheWorkspaces, workspaces) &&
        _scopedCacheWsFilter == sidebarWorkspaceFilter) {
      return;
    }

    _scopedCacheSessions = sessions;
    _scopedCacheWorkspaces = workspaces;
    _scopedCacheWsFilter = sidebarWorkspaceFilter;
    SessionsSidebar.debugCacheMetrics?.scopedCounterRebuilds++;

    final wsFilterTrim = sidebarWorkspaceFilter?.trim() ?? '';
    final normWsFilter = wsFilterTrim.isNotEmpty ? _normalizeDirPath(wsFilterTrim) : '';
    final chipWsItem = _findWorkspaceForFilter(workspaces, wsFilterTrim, normWsFilter);
    final normChipItemPath = (chipWsItem != null && chipWsItem.path.isNotEmpty)
        ? _normalizeDirPath(chipWsItem.path)
        : '';

    var runningCnt = 0;
    var pendingCnt = 0;
    var unreadCnt = 0;
    var crossPendingCnt = 0;
    final hasWsFilter = sidebarWorkspaceFilter != null;

    for (final s in sessions) {
      if (s.archived) continue;
      final inScope = _sessionMatchesWorkspaceFilter(
        s,
        wsFilterTrim,
        normWsFilter,
        chipWsItem,
        normChipItemPath,
      );
      if (inScope) {
        if (s.running) runningCnt++;
        if (s.pendingApproval) pendingCnt++;
        if (s.unread) unreadCnt++;
      } else if (hasWsFilter && s.pendingApproval) {
        crossPendingCnt++;
      }
    }

    _cachedChipWsItem = chipWsItem;
    _cachedScopedRunningCount = runningCnt;
    _cachedScopedPendingCount = pendingCnt;
    _cachedScopedUnreadCount = unreadCnt;
    _cachedScopedHasPending = pendingCnt > 0;
    _cachedCrossWorkspacePendingCount = crossPendingCnt;
  }

  void _ensureBaseFilteredAndBranches({
    required List<ChatSessionItem> sessions,
    required List<WorkspaceItem> workspaces,
    required Map<String, SessionBranchNode> sessionBranches,
    required String? sidebarWorkspaceFilter,
    required String searchQuery,
    required Map<String, String> searchSnippets,
    required SessionFilter filter,
  }) {
    if (identical(_cacheSessions, sessions) &&
        identical(_cacheWorkspaces, workspaces) &&
        identical(_cacheSessionBranches, sessionBranches) &&
        _cacheWsFilter == sidebarWorkspaceFilter &&
        _cacheSearchQuery == searchQuery &&
        identical(_cacheSearchSnippets, searchSnippets) &&
        _cacheFilter == filter &&
        _cacheMultiSelect == _multiSelectMode) {
      return;
    }

    _cacheSessions = sessions;
    _cacheWorkspaces = workspaces;
    _cacheSessionBranches = sessionBranches;
    _cacheWsFilter = sidebarWorkspaceFilter;
    _cacheSearchQuery = searchQuery;
    _cacheSearchSnippets = searchSnippets;
    _cacheFilter = filter;
    _cacheMultiSelect = _multiSelectMode;
    _baseStageVersion++;
    SessionsSidebar.debugCacheMetrics?.baseFilterAndBranchRebuilds++;

    final q = searchQuery.trim().toLowerCase();
    _cacheSearchQueryTrimmed = q;
    final wsFilter = sidebarWorkspaceFilter?.trim() ?? '';
    final normWsFilter = wsFilter.isNotEmpty ? _normalizeDirPath(wsFilter) : '';
    final filterWsItem = _findWorkspaceForFilter(workspaces, wsFilter, normWsFilter);
    final normFilterItemPath =
        (filterWsItem != null && filterWsItem.path.isNotEmpty)
            ? _normalizeDirPath(filterWsItem.path)
            : '';

    final matched = <ChatSessionItem>[];
    for (final s in sessions) {
      if (!_sessionMatchesWorkspaceFilter(
        s,
        wsFilter,
        normWsFilter,
        filterWsItem,
        normFilterItemPath,
      )) {
        continue;
      }
      if (q.isNotEmpty &&
          !s.title.toLowerCase().contains(q) &&
          !(s.workspaceName?.toLowerCase().contains(q) ?? false) &&
          !(s.cwd?.toLowerCase().contains(q) ?? false) &&
          !searchSnippets.containsKey(s.id)) {
        continue;
      }
      final matchesFilter = switch (filter) {
        SessionFilter.all => !s.archived,
        SessionFilter.running => !s.archived && s.running,
        SessionFilter.pending => !s.archived && s.pendingApproval,
        SessionFilter.unread => !s.archived && s.unread,
        SessionFilter.archived => s.archived,
      };
      if (matchesFilter) {
        matched.add(s);
      }
    }
    matched.sort((a, b) {
      final pinCmp = (b.pinned ? 1 : 0) - (a.pinned ? 1 : 0);
      if (pinCmp != 0) return pinCmp;
      final tsCmp = (b.updatedAt ?? 0).compareTo(a.updatedAt ?? 0);
      return tsCmp != 0 ? tsCmp : a.id.compareTo(b.id);
    });
    _cachedMatchedSorted = matched;

    // O(N + B) hash-indexed branch family resolution (replaces prior O(N × B) scan).
    if (q.isEmpty && !_multiSelectMode && sessionBranches.isNotEmpty && matched.length >= 2) {
      final branchParticipantIds = <String>{};
      for (final entry in sessionBranches.entries) {
        branchParticipantIds.add(entry.key);
        final node = entry.value;
        final parentId = node.parentSessionId;
        if (parentId != null && parentId.isNotEmpty) {
          branchParticipantIds.add(parentId);
        }
        if (node.rootSessionId.isNotEmpty) {
          branchParticipantIds.add(node.rootSessionId);
        }
      }

      final resolvedRoots = <String, String>{};
      String resolveRoot(String sid) {
        final cached = resolvedRoots[sid];
        if (cached != null) return cached;
        final directRoot = sessionBranches[sid]?.rootSessionId;
        if (directRoot != null && directRoot.isNotEmpty) {
          resolvedRoots[sid] = directRoot;
          return directRoot;
        }
        var cur = sid;
        final path = <String>[cur];
        final seen = <String>{cur};
        String root = cur;
        while (true) {
          final p = sessionBranches[cur]?.parentSessionId;
          if (p == null || p.isEmpty || !seen.add(p)) {
            root = cur;
            break;
          }
          final pCached = resolvedRoots[p];
          if (pCached != null) {
            root = pCached;
            break;
          }
          final pRoot = sessionBranches[p]?.rootSessionId;
          if (pRoot != null && pRoot.isNotEmpty) {
            root = pRoot;
            break;
          }
          path.add(p);
          cur = p;
        }
        for (final id in path) {
          resolvedRoots[id] = root;
        }
        return root;
      }

      final families = <String, List<ChatSessionItem>>{};
      for (final s in matched) {
        if (!branchParticipantIds.contains(s.id)) continue;
        final root = resolveRoot(s.id);
        families.putIfAbsent(root, () => <ChatSessionItem>[]).add(s);
      }

      final multiMemberFamilies = <String, List<ChatSessionItem>>{};
      final sessionToFamilyRoot = <String, String>{};
      final defaultRepByFamilyRoot = <String, String>{};
      for (final entry in families.entries) {
        final members = entry.value;
        if (members.length < 2) continue;
        final rootId = entry.key;
        multiMemberFamilies[rootId] = members;
        ChatSessionItem? busyMatch;
        for (final m in members) {
          sessionToFamilyRoot[m.id] = rootId;
          if (busyMatch == null && (m.pendingApproval || m.running)) {
            busyMatch = m;
          }
        }
        defaultRepByFamilyRoot[rootId] = (busyMatch ?? members.first).id;
      }
      _cachedMultiMemberFamilies = multiMemberFamilies;
      _cachedSessionToFamilyRoot = sessionToFamilyRoot;
      _cachedDefaultRepByFamilyRoot = defaultRepByFamilyRoot;
    } else {
      _cachedMultiMemberFamilies = const {};
      _cachedSessionToFamilyRoot = const {};
      _cachedDefaultRepByFamilyRoot = const {};
    }
  }

  /// Returns [activeSessionId] ONLY when it belongs to a collapsed multi-member
  /// branch family AND differs from that family's default representative.
  /// For all regular sessions, expanded branches, and default representatives,
  /// this returns `null` so switching sessions triggers ZERO regrouping!
  String? _resolveCollapsedBranchActiveOverride(String? activeSessionId) {
    if (activeSessionId == null || _cachedMultiMemberFamilies.isEmpty) {
      return null;
    }
    final rootId = _cachedSessionToFamilyRoot[activeSessionId];
    if (rootId == null || _expandedBranchRoots.contains(rootId)) {
      return null;
    }
    if (_cachedDefaultRepByFamilyRoot[rootId] == activeSessionId) {
      return null;
    }
    return activeSessionId;
  }

  void _ensureGroupedSections({
    required List<WorkspaceItem> workspaces,
    required Map<String, SessionBranchNode> sessionBranches,
    required SessionGroupMode groupMode,
    required String? activeSessionId,
  }) {
    final activeOverride = _resolveCollapsedBranchActiveOverride(activeSessionId);
    if (_groupCacheBaseVer == _baseStageVersion &&
        _cacheGroupMode == groupMode &&
        _cacheExpandedBranchVer == _expandedBranchRootsVersion &&
        _cacheCollapsedBranchActiveOverride == activeOverride) {
      return;
    }

    _groupCacheBaseVer = _baseStageVersion;
    _cacheGroupMode = groupMode;
    _cacheExpandedBranchVer = _expandedBranchRootsVersion;
    _cacheCollapsedBranchActiveOverride = activeOverride;
    _groupStageVersion++;
    SessionsSidebar.debugCacheMetrics?.branchGroupingRebuilds++;

    final branchBadgeMap = <String, _BranchBadgeMeta>{};
    final hiddenSiblingIds = <String>{};
    if (_cachedMultiMemberFamilies.isNotEmpty) {
      for (final entry in _cachedMultiMemberFamilies.entries) {
        final rootId = entry.key;
        final members = entry.value;
        final familyIdSet = {for (final m in members) m.id};
        final isExpanded = _expandedBranchRoots.contains(rootId);
        if (isExpanded) {
          for (final m in members) {
            final node = sessionBranches[m.id];
            final String originTag;
            if (m.id == rootId) {
              originTag = '主线';
            } else if (node != null && node.branchTurnIndex > 0) {
              originTag = '第${node.branchTurnIndex + 1}轮分叉';
            } else {
              originTag = '首轮分支';
            }
            branchBadgeMap[m.id] = (
              rootId: rootId,
              count: members.length,
              expanded: true,
              originTag: originTag,
              siblingPending: false,
              siblingRunning: false,
              siblingUnread: false,
              familyIds: familyIdSet,
            );
          }
        } else {
          ChatSessionItem? rep;
          if (activeOverride != null) {
            for (final m in members) {
              if (m.id == activeOverride) {
                rep = m;
                break;
              }
            }
          }
          if (rep == null) {
            final defaultRepId = _cachedDefaultRepByFamilyRoot[rootId];
            for (final m in members) {
              if (m.id == defaultRepId) {
                rep = m;
                break;
              }
            }
            rep ??= members.first;
          }
          var siblingPending = false;
          var siblingRunning = false;
          var siblingUnread = false;
          for (final m in members) {
            if (m.id == rep.id) continue;
            hiddenSiblingIds.add(m.id);
            if (m.pendingApproval) siblingPending = true;
            if (m.running) siblingRunning = true;
            if (m.unread) siblingUnread = true;
          }
          branchBadgeMap[rep.id] = (
            rootId: rootId,
            count: members.length,
            expanded: false,
            originTag: null,
            siblingPending: siblingPending,
            siblingRunning: siblingRunning,
            siblingUnread: siblingUnread,
            familyIds: familyIdSet,
          );
        }
      }
    }
    _cachedBranchBadgeBySessionId = branchBadgeMap;

    final sections = <_SidebarGroupSection>[];
    final groupKeyBySessionId = <String, String>{};
    var ungroupedWithCwdCount = 0;

    if (groupMode == SessionGroupMode.workspace) {
      final wsById = {for (final w in workspaces) w.id: w};
      final wsByPath = {
        for (final w in workspaces)
          if (w.path.isNotEmpty) _normalizeDirPath(w.path): w,
      };
      final buckets = <String, _MutableWorkspaceGroupBucket>{};

      for (final s in _cachedMatchedSorted) {
        if (hiddenSiblingIds.isNotEmpty && hiddenSiblingIds.contains(s.id)) {
          continue;
        }
        String key;
        String label;
        bool explicit = false;
        String? dirPath = s.cwd;
        if (s.workspaceId != null && s.workspaceId!.isNotEmpty) {
          final w = wsById[s.workspaceId!];
          key = 'ws:${s.workspaceId}';
          label = (w != null && w.name.isNotEmpty)
              ? w.name
              : (s.workspaceName?.isNotEmpty == true ? s.workspaceName! : s.workspaceId!);
          explicit = true;
          dirPath = w?.path ?? s.cwd;
        } else if (s.cwd != null && s.cwd!.isNotEmpty) {
          final clean = _normalizeDirPath(s.cwd!);
          final w = wsByPath[clean];
          if (w != null && w.explicit) {
            key = 'ws:${w.id}';
            label = w.name;
            explicit = true;
            dirPath = w.path;
          } else {
            ungroupedWithCwdCount++;
            final idx = clean.lastIndexOf('/');
            final folder = idx >= 0 && idx < clean.length - 1 ? clean.substring(idx + 1) : clean;
            key = 'dir:$clean';
            label = folder;
            explicit = false;
            dirPath = clean;
          }
        } else {
          key = 'ungrouped';
          label = '未分组';
        }
        final bucket = buckets.putIfAbsent(
          key,
          () => _MutableWorkspaceGroupBucket(
            key: key,
            label: label,
            explicit: explicit,
            dirPath: dirPath,
          ),
        );
        bucket.label = label;
        bucket.explicit = explicit;
        bucket.dirPath = dirPath;
        bucket.sessions.add(s);
        if (s.pinned) bucket.hasPinned = true;
        final ts = s.updatedAt ?? 0;
        if (ts > bucket.maxUpdated) bucket.maxUpdated = ts;
        if (s.pendingApproval) bucket.pendingCount++;
        if (s.running) bucket.runningCount++;
        if (s.unread) bucket.unreadCount++;
        groupKeyBySessionId[s.id] = key;
      }

      final orderedBuckets = buckets.values.toList()
        ..sort((a, b) {
          if (a.key == b.key) return 0;
          if (a.key == 'ungrouped') return 1;
          if (b.key == 'ungrouped') return -1;
          final aHasPinned = a.hasPinned ? 0 : 1;
          final bHasPinned = b.hasPinned ? 0 : 1;
          if (aHasPinned != bHasPinned) return aHasPinned.compareTo(bHasPinned);
          final timeCmp = b.maxUpdated.compareTo(a.maxUpdated);
          if (timeCmp != 0) return timeCmp;
          final ea = a.explicit ? 0 : 1;
          final eb = b.explicit ? 0 : 1;
          return ea.compareTo(eb);
        });

      for (final bucket in orderedBuckets) {
        sections.add(_SidebarGroupSection(
          groupKey: bucket.key,
          title: bucket.label,
          isWorkspace: true,
          isExplicitWorkspace: bucket.explicit,
          dirPath: bucket.dirPath,
          pendingCount: bucket.pendingCount,
          runningCount: bucket.runningCount,
          unreadCount: bucket.unreadCount,
          sessions: bucket.sessions,
        ));
      }
    } else {
      final dateBuckets = <String, _MutableWorkspaceGroupBucket>{};
      for (final s in _cachedMatchedSorted) {
        if (hiddenSiblingIds.isNotEmpty && hiddenSiblingIds.contains(s.id)) {
          continue;
        }
        final key = 'date:${s.group}';
        final bucket = dateBuckets.putIfAbsent(
          s.group,
          () => _MutableWorkspaceGroupBucket(
            key: key,
            label: s.group,
            explicit: false,
            dirPath: null,
          ),
        );
        bucket.sessions.add(s);
        if (s.pendingApproval) bucket.pendingCount++;
        if (s.running) bucket.runningCount++;
        if (s.unread) bucket.unreadCount++;
        groupKeyBySessionId[s.id] = key;
      }

      const groupOrder = ['今天', '昨天', '本周', '更早'];
      void emitDateBucket(_MutableWorkspaceGroupBucket bucket) {
        sections.add(_SidebarGroupSection(
          groupKey: bucket.key,
          title: bucket.label,
          isWorkspace: false,
          isExplicitWorkspace: false,
          pendingCount: bucket.pendingCount,
          runningCount: bucket.runningCount,
          unreadCount: bucket.unreadCount,
          sessions: bucket.sessions,
        ));
      }

      for (final g in groupOrder) {
        final bucket = dateBuckets[g];
        if (bucket != null && bucket.sessions.isNotEmpty) {
          emitDateBucket(bucket);
        }
      }
      for (final entry in dateBuckets.entries) {
        if (!groupOrder.contains(entry.key) && entry.value.sessions.isNotEmpty) {
          emitDateBucket(entry.value);
        }
      }
    }

    _cachedSections = sections;
    _cachedGroupKeyBySessionId = groupKeyBySessionId;
    _cachedUngroupedWithCwdCount = ungroupedWithCwdCount;
  }

  void _ensureFlatItems({
    required List<ChatSessionItem> sessions,
    required List<WorkspaceItem> workspaces,
    required Map<String, SessionBranchNode> sessionBranches,
    required String? sidebarWorkspaceFilter,
    required String searchQuery,
    required Map<String, String> searchSnippets,
    required SessionFilter filter,
    required SessionGroupMode groupMode,
    required String? activeSessionId,
  }) {
    _ensureBaseFilteredAndBranches(
      sessions: sessions,
      workspaces: workspaces,
      sessionBranches: sessionBranches,
      sidebarWorkspaceFilter: sidebarWorkspaceFilter,
      searchQuery: searchQuery,
      searchSnippets: searchSnippets,
      filter: filter,
    );
    _ensureGroupedSections(
      workspaces: workspaces,
      sessionBranches: sessionBranches,
      groupMode: groupMode,
      activeSessionId: activeSessionId,
    );

    // O(1) auto-expand if the newly active session sits inside a collapsed group.
    final activeGroupKey =
        activeSessionId != null ? _cachedGroupKeyBySessionId[activeSessionId] : null;
    if (activeGroupKey != null &&
        activeSessionId != _lastAutoExpandedSessionId &&
        _collapsedGroups.remove(activeGroupKey)) {
      _lastAutoExpandedSessionId = activeSessionId;
      final hostKey = _lastHostId;
      if (hostKey != null) {
        _persistedCollapsedByHost[hostKey] = Set<String>.of(_collapsedGroups);
      }
      _collapsedGroupsVersion++;
    }

    final searchActive = _cacheSearchQueryTrimmed.isNotEmpty;
    if (_flatCacheGroupStageVer == _groupStageVersion &&
        _flatCacheCollapsedVer == _collapsedGroupsVersion &&
        _flatCacheSearchActive == searchActive) {
      return;
    }

    _flatCacheGroupStageVer = _groupStageVersion;
    _flatCacheCollapsedVer = _collapsedGroupsVersion;
    _flatCacheSearchActive = searchActive;
    SessionsSidebar.debugCacheMetrics?.flatListRebuilds++;

    final flatItems = <Object>[];
    final visibleSessionIds = <String>{};
    for (final sec in _cachedSections) {
      final collapsed = !searchActive && _collapsedGroups.contains(sec.groupKey);
      flatItems.add(_SidebarGroupHeader(
        groupKey: sec.groupKey,
        title: sec.title,
        count: sec.sessions.length,
        isWorkspace: sec.isWorkspace,
        isExplicitWorkspace: sec.isExplicitWorkspace,
        dirPath: sec.dirPath,
        collapsed: collapsed,
        pendingCount: sec.pendingCount,
        runningCount: sec.runningCount,
        unreadCount: sec.unreadCount,
      ));
      if (!collapsed) {
        flatItems.addAll(sec.sessions);
        for (final s in sec.sessions) {
          visibleSessionIds.add(s.id);
        }
      }
    }

    _cachedFlatItems = flatItems;
    _cachedVisibleSessionIds = visibleSessionIds;
  }

  void _exitMultiSelectRestoringCollapsed() {
    _multiSelectMode = false;
    _selectedIds.clear();
    if (_collapsedBeforeMultiSelect != null) {
      _collapsedGroups
        ..clear()
        ..addAll(_collapsedBeforeMultiSelect!);
      _collapsedBeforeMultiSelect = null;
      _collapsedGroupsVersion++;
    }
  }

  bool _handleDrawerBack() {
    if (!mounted) return false;
    if (_SessionListRowState.closeAnyOpenSwipe()) {
      return true;
    }
    if (_multiSelectMode) {
      setState(_exitMultiSelectRestoringCollapsed);
      return true;
    }
    if (_searchCtrl.text.isNotEmpty || ref.read(appProvider).searchQuery.isNotEmpty) {
      _searchCtrl.clear();
      ref.read(appProvider.notifier).setSearchQuery('');
      FocusScope.of(context).unfocus();
      return true;
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    final init = ref.read(appProvider);
    _searchCtrl = TextEditingController(text: init.searchQuery);
    _lastHostId = init.activeHostId;
    final savedCollapsed = _persistedCollapsedByHost[_lastHostId];
    if (savedCollapsed != null && savedCollapsed.isNotEmpty) {
      _collapsedGroups.addAll(savedCollapsed);
    }
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.backHandlerNotifier?.value = _handleDrawerBack;
      });
    } else {
      widget.backHandlerNotifier?.value = _handleDrawerBack;
    }
  }

  @override
  void didUpdateWidget(covariant SessionsSidebar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.backHandlerNotifier != widget.backHandlerNotifier) {
      if (oldWidget.backHandlerNotifier?.value == _handleDrawerBack) {
        oldWidget.backHandlerNotifier?.value = null;
      }
      widget.backHandlerNotifier?.value = _handleDrawerBack;
    }
  }

  @override
  void dispose() {
    if (widget.backHandlerNotifier?.value == _handleDrawerBack) {
      widget.backHandlerNotifier?.value = null;
    }
    _searchCtrl.dispose();
    _listScrollCtrl.dispose();
    _searchFocused.dispose();
    super.dispose();
  }

  bool _isSameHostAndSessionStillPresent({
    required String hostId,
    required int hostGen,
    String? sessionId,
  }) {
    if (!mounted) return false;
    if (_hostSwitchGen != hostGen) return false;
    final latest = ref.read(appProvider);
    if (latest.activeHostId != hostId) return false;
    if (sessionId != null && !latest.sessions.any((item) => item.id == sessionId)) {
      return false;
    }
    return true;
  }

  bool _isSameTemporaryChatContext({
    required String hostIdBefore,
    required int hostGenBefore,
    required String? sessionIdBefore,
    required int sessionRenderGenBefore,
    required int actionGen,
  }) {
    if (!mounted) return false;
    if (_drawerActionGen != actionGen || _hostSwitchGen != hostGenBefore) {
      return false;
    }
    final latest = ref.read(appProvider);
    if (latest.activeHostId != hostIdBefore) return false;
    if (!latest.isTemporaryChat) return false;
    if (latest.sessionRenderGen != sessionRenderGenBefore) return false;
    if (sessionIdBefore != null && latest.activeSessionId != sessionIdBefore) {
      return false;
    }
    return true;
  }

  void _openRenameSheet(BuildContext context, ChatSessionItem s) {
    showRenameSessionSheet(context, ref, s);
  }

  Future<void> _confirmAndDeleteSession(
    BuildContext context,
    ChatSessionItem s, {
    String? expectedHostId,
    int? expectedHostGen,
    int? expectedActionGen,
  }) async {
    final ctrl = ref.read(appProvider.notifier);
    final hostIdBefore = expectedHostId ?? ref.read(appProvider).activeHostId;
    final hostGenBefore = expectedHostGen ?? _hostSwitchGen;
    final actionGen = expectedActionGen ?? ++_drawerActionGen;
    if (!mounted ||
        !context.mounted ||
        _drawerActionGen != actionGen ||
        !_isSameHostAndSessionStillPresent(
          hostId: hostIdBefore,
          hostGen: hostGenBefore,
          sessionId: s.id,
        )) {
      return;
    }
    final branchMeta = _cachedBranchBadgeBySessionId[s.id];
    final hasSiblings = (branchMeta?.familyIds.length ?? 0) >= 2;
    final kernelShortName = ref.read(appProvider).kernel.descriptor.effectiveShortName;
    final ok = await showGrassBagConfirmDialog(
      context,
      title: hasSiblings ? '删除当前分支「${s.title}」？' : '删除「${s.title}」？',
      message: hasSiblings
          ? '仅删除当前分支对话，其余 ${branchMeta!.familyIds.length - 1} 个同源分支将予以保留。'
          : '删除后该对话历史将从当前 $kernelShortName 主机移除，不可恢复。',
      confirmLabel: '删除',
      isDestructive: true,
    );
    if (ok &&
        _drawerActionGen == actionGen &&
        _isSameHostAndSessionStillPresent(
          hostId: hostIdBefore,
          hostGen: hostGenBefore,
          sessionId: s.id,
        )) {
      ctrl.deleteSessionsBatch({s.id});
    }
  }

  Future<void> _startNewChatFromDrawer({String? workspace}) async {
    final snap = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    final targetWs = workspace ?? snap.sidebarWorkspaceFilter;
    if (snap.isTemporaryChat && !snap.isEmptyChat) {
      if (_pendingTempExitDialog) return;
      final hostIdBefore = snap.activeHostId;
      final hostGenBefore = _hostSwitchGen;
      final sessionIdBefore = snap.activeSessionId;
      final sessionRenderGenBefore = snap.sessionRenderGen;
      final actionGen = ++_drawerActionGen;
      _pendingTempExitDialog = true;
      final bool ok;
      try {
        ok = await showGrassBagConfirmDialog(
          context,
          title: '退出并新建对话？',
          message: '退出时清理聊天、附件和临时工作区。原件不删，工作区外的修改不撤回。',
          confirmLabel: '退出并新建',
          isDestructive: true,
        );
      } finally {
        _pendingTempExitDialog = false;
      }
      if (!ok ||
          !_isSameTemporaryChatContext(
            hostIdBefore: hostIdBefore,
            hostGenBefore: hostGenBefore,
            sessionIdBefore: sessionIdBefore,
            sessionRenderGenBefore: sessionRenderGenBefore,
            actionGen: actionGen,
          )) {
        return;
      }
    } else {
      _drawerActionGen++;
    }
    ctrl.startNewChat(workspace: targetWs);
    widget.onCloseDrawer?.call();
  }

  Future<void> _toggleTemporaryChatFromDrawer() async {
    final snap = ref.read(appProvider);
    final ctrl = ref.read(appProvider.notifier);
    if (snap.isTemporaryChat) {
      if (!snap.isEmptyChat) {
        if (_pendingTempExitDialog) return;
        final hostIdBefore = snap.activeHostId;
        final hostGenBefore = _hostSwitchGen;
        final sessionIdBefore = snap.activeSessionId;
        final sessionRenderGenBefore = snap.sessionRenderGen;
        final actionGen = ++_drawerActionGen;
        _pendingTempExitDialog = true;
        final bool ok;
        try {
          ok = await showGrassBagConfirmDialog(
            context,
            title: '退出临时聊天？',
            message: '退出时清理聊天、附件和临时工作区。原件不删，工作区外的修改不撤回。',
            confirmLabel: '退出并清理',
            isDestructive: true,
          );
        } finally {
          _pendingTempExitDialog = false;
        }
        if (!ok ||
            !_isSameTemporaryChatContext(
              hostIdBefore: hostIdBefore,
              hostGenBefore: hostGenBefore,
              sessionIdBefore: sessionIdBefore,
              sessionRenderGenBefore: sessionRenderGenBefore,
              actionGen: actionGen,
            )) {
          return;
        }
      } else {
        _drawerActionGen++;
      }
      ctrl.exitTemporaryChat();
    } else {
      _drawerActionGen++;
      ctrl.startTemporaryChat();
    }
    widget.onCloseDrawer?.call();
  }

  GrassBagLongPressMenuSpec _buildSessionActionsSpec(
    BuildContext context,
    ChatSessionItem s,
  ) {
    final ctrl = ref.read(appProvider.notifier);
    final hostIdAtMenuOpen = ref.read(appProvider).activeHostId;
    final hostGenAtMenuOpen = _hostSwitchGen;
    return GrassBagLongPressMenuSpec(
      headerTitle: s.title,
      menuWidth: 248.0,
      quickActions: [
        GrassBagContextMenuQuickAction(
          label: s.pinned ? '取消置顶' : '置顶',
          icon: s.pinned ? CupertinoIcons.pin_slash_fill : CupertinoIcons.pin_fill,
          selected: s.pinned,
          onTap: () {
            if (!_isSameHostAndSessionStillPresent(
              hostId: hostIdAtMenuOpen,
              hostGen: hostGenAtMenuOpen,
              sessionId: s.id,
            )) {
              return;
            }
            _drawerActionGen++;
            ctrl.togglePinSession(s.id);
          },
        ),
        GrassBagContextMenuQuickAction(
          label: '重命名',
          icon: CupertinoIcons.pencil,
          onTap: () async {
            final actionGen = ++_drawerActionGen;
            await Future<void>.delayed(const Duration(milliseconds: 90));
            if (!mounted ||
                !context.mounted ||
                _drawerActionGen != actionGen ||
                !_isSameHostAndSessionStillPresent(
                  hostId: hostIdAtMenuOpen,
                  hostGen: hostGenAtMenuOpen,
                  sessionId: s.id,
                )) {
              return;
            }
            _openRenameSheet(context, s);
          },
        ),
        GrassBagContextMenuQuickAction(
          label: s.archived ? '还原' : '归档',
          icon: CupertinoIcons.archivebox_fill,
          onTap: () {
            if (!_isSameHostAndSessionStillPresent(
              hostId: hostIdAtMenuOpen,
              hostGen: hostGenAtMenuOpen,
              sessionId: s.id,
            )) {
              return;
            }
            _drawerActionGen++;
            ctrl.toggleArchiveSession(s.id);
          },
        ),
      ],
      items: [
        GrassBagContextMenuItem(
          label: '多选批量管理',
          icon: CupertinoIcons.checkmark_circle,
          onTap: () {
            if (!_isSameHostAndSessionStillPresent(
              hostId: hostIdAtMenuOpen,
              hostGen: hostGenAtMenuOpen,
              sessionId: s.id,
            )) {
              return;
            }
            _drawerActionGen++;
            setState(() {
              if (!_multiSelectMode) {
                _collapsedBeforeMultiSelect = Set<String>.of(_collapsedGroups);
                _collapsedGroups.clear();
                _collapsedGroupsVersion++;
                _multiSelectMode = true;
              }
              _selectedIds.add(s.id);
            });
          },
        ),
        if (ref.read(appProvider).workspaces.isNotEmpty)
          GrassBagContextMenuItem(
            label: '移入工作区…',
            icon: CupertinoIcons.folder_badge_plus,
            onTap: () async {
              final actionGen = ++_drawerActionGen;
              await Future<void>.delayed(const Duration(milliseconds: 90));
              if (!mounted ||
                  !context.mounted ||
                  _drawerActionGen != actionGen ||
                  !_isSameHostAndSessionStillPresent(
                    hostId: hostIdAtMenuOpen,
                    hostGen: hostGenAtMenuOpen,
                    sessionId: s.id,
                  )) {
                return;
              }
              final snap = ref.read(appProvider);
              if (snap.workspaces.isEmpty) return;
              var moveDispatched = false;
              await showGrassBagSheet<void>(
                context,
                title: '移入工作区',
                subtitle: '将「${s.title}」归入指定项目工作区',
                icon: CupertinoIcons.folder_fill,
                bodyBuilder: (sheetCtx) {
                  final t = GrassBagTokens.of(sheetCtx);
                  return GrassBagSheetSection(
                    children: [
                      for (final ws in snap.workspaces)
                        GrassBagListTile(
                          leading: GrassBagSquircleIcon(
                            icon: CupertinoIcons.folder_fill,
                            color: ws.id == s.workspaceId ? t.ok : t.primary,
                            size: 32,
                            iconSize: 15,
                          ),
                          title: Text(ws.name, style: TextStyle(fontWeight: FontWeight.w600, color: t.text)),
                          subtitle: ws.path.isNotEmpty ? Text(ws.path, maxLines: 1, overflow: TextOverflow.ellipsis) : null,
                          trailing: ws.id == s.workspaceId
                              ? Icon(CupertinoIcons.checkmark_alt, size: 16, color: t.ok)
                              : null,
                          onTap: () async {
                            if (moveDispatched) return;
                            moveDispatched = true;
                            Navigator.of(sheetCtx).pop();
                            if (_drawerActionGen != actionGen ||
                                !_isSameHostAndSessionStillPresent(
                                  hostId: hostIdAtMenuOpen,
                                  hostGen: hostGenAtMenuOpen,
                                  sessionId: s.id,
                                )) {
                              return;
                            }
                            final latestWorkspaces = ref.read(appProvider).workspaces;
                            final wsStillValid = latestWorkspaces.any(
                              (w) => w.id == ws.id && w.path == ws.path,
                            );
                            if (!wsStillValid) return;
                            await ctrl.moveSessionToWorkspace(s.id, ws);
                          },
                        ),
                    ],
                  );
                },
              );
            },
          ),
        GrassBagContextMenuItem(
          label: (_cachedBranchBadgeBySessionId[s.id]?.familyIds.length ?? 0) >= 2
              ? '仅删除当前分支'
              : '删除对话',
          icon: CupertinoIcons.trash_fill,
          destructive: true,
          dividerBefore: true,
          onTap: () async {
            final actionGen = ++_drawerActionGen;
            await Future<void>.delayed(const Duration(milliseconds: 90));
            if (!mounted || !context.mounted || _drawerActionGen != actionGen) return;
            await _confirmAndDeleteSession(
              context,
              s,
              expectedHostId: hostIdAtMenuOpen,
              expectedHostGen: hostGenAtMenuOpen,
              expectedActionGen: actionGen,
            );
          },
        ),
        if (_cachedBranchBadgeBySessionId[s.id] != null &&
            !_cachedBranchBadgeBySessionId[s.id]!.expanded &&
            _cachedBranchBadgeBySessionId[s.id]!.familyIds.length >= 2)
          GrassBagContextMenuItem(
            label: '删除整组分支 (${_cachedBranchBadgeBySessionId[s.id]!.familyIds.length})',
            icon: CupertinoIcons.trash,
            destructive: true,
            onTap: () async {
              final familyIds = Set<String>.of(_cachedBranchBadgeBySessionId[s.id]!.familyIds);
              final actionGen = ++_drawerActionGen;
              await Future<void>.delayed(const Duration(milliseconds: 90));
              if (!mounted ||
                  !context.mounted ||
                  _drawerActionGen != actionGen ||
                  !_isSameHostAndSessionStillPresent(
                    hostId: hostIdAtMenuOpen,
                    hostGen: hostGenAtMenuOpen,
                    sessionId: s.id,
                  )) {
                return;
              }
              final ok = await showGrassBagConfirmDialog(
                context,
                title: '删除整组 ${familyIds.length} 个分支？',
                message: '将同时移除「${s.title}」及其全部同源分支，删除后不可恢复。',
                confirmLabel: '全部删除',
                isDestructive: true,
              );
              if (ok &&
                  _drawerActionGen == actionGen &&
                  _isSameHostAndSessionStillPresent(
                    hostId: hostIdAtMenuOpen,
                    hostGen: hostGenAtMenuOpen,
                    sessionId: s.id,
                  )) {
                final existingIds = {for (final item in ref.read(appProvider).sessions) item.id};
                final validFamilyIds = familyIds.intersection(existingIds);
                if (validFamilyIds.isNotEmpty) {
                  ctrl.deleteSessionsBatch(validFamilyIds);
                }
              }
            },
          ),
      ],
    );
  }

  void _openSessionActionsSheet(
    BuildContext context,
    ChatSessionItem s, {
    Offset? anchor,
    Rect? targetRect,
  }) {
    final tier = ref.read(appProvider).glassTier;
    final spec = _buildSessionActionsSpec(context, s);
    unawaited(
      showGrassBagGlassContextMenu(
        context,
        tier: tier,
        targetRect: targetRect,
        globalAnchor: anchor,
        headerTitle: spec.headerTitle,
        quickActions: spec.quickActions,
        menuWidth: spec.menuWidth,
        items: spec.items,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Narrow rebuild scope: NEVER select computed list getters like `s.filteredSessions`!
    // Streaming token deltas, chat turns, step toggles, and toasts trigger ZERO rebuilds!
    final state = ref.watch(
      appProvider.select(
        (s) => (
          workspaces: s.workspaces,
          sessions: s.sessions,
          sessionBranches: s.sessionBranches,
          loadingSessions: s.loadingSessions,
          loadingSession: s.loadingSession,
          activeSessionId: s.activeSessionId,
          activeWorkspace: s.activeWorkspace,
          sidebarWorkspaceFilter: s.sidebarWorkspaceFilter,
          sessionGroupMode: s.sessionGroupMode,
          searchQuery: s.searchQuery,
          searchingSessions: s.searchingSessions,
          searchSnippets: s.searchSnippets,
          filter: s.filter,
          activeHostId: s.activeHostId,
          activeHost: s.activeHost,
          localHost: s.localHost,
          hasUnignoredAppUpdate: s.hasUnignoredAppUpdate,
          isActiveHostDesktop: s.isActiveHostDesktop,
          localStep: AndroidRuntimeStep.read(s),
          hostStatusLabel: s.hostStatusLabel(s.activeHost),
          hostIsHealthy: s.hostIsHealthy(s.activeHost),
          hostIsConnecting: s.hostIsConnecting(s.activeHost),
          hostHasError: s.hostHasError(s.activeHost),
          connectionPhase: s.connectionPhase,
          glassTier: s.glassTier,
          isTemporaryChat: s.isTemporaryChat,
          kernelShortName: s.kernel.descriptor.effectiveShortName,
        ),
      ),
    );
    if (_lastHostId != state.activeHostId) {
      _lastHostId = state.activeHostId;
      _hostSwitchGen++;
      _drawerActionGen++;
      _multiSelectMode = false;
      _collapsedBeforeMultiSelect = null;
      _lastAutoExpandedSessionId = null;
      _selectedIds.clear();
      _expandedBranchRoots.clear();
      _expandedBranchRootsVersion++;
      _collapsedGroups
        ..clear()
        ..addAll(_persistedCollapsedByHost[state.activeHostId] ?? const <String>{});
      _collapsedGroupsVersion++;
    }
    if (_multiSelectMode &&
        (_cacheFilter != state.filter ||
            _cacheWsFilter != state.sidebarWorkspaceFilter ||
            _cacheSearchQuery != state.searchQuery)) {
      _exitMultiSelectRestoringCollapsed();
    }
    if (state.searchQuery.isEmpty && _searchCtrl.text.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && ref.read(appProvider).searchQuery.isEmpty && _searchCtrl.text.isNotEmpty) {
          _searchCtrl.clear();
        }
      });
    }
    final ctrl = ref.read(appProvider.notifier);
    final t = GrassBagTokens.of(context);
    final dockMetrics = GbViewportMetrics.of(context);
    final viewPad = MediaQuery.viewPaddingOf(context);
    final topInset = viewPad.top;
    final botInset = viewPad.bottom;
    final leftInset = viewPad.left;
    final topPad = 4.0;
    final botPad = 4.0;
    final dockedMacBarH = GrassBagAppleNativeUi.isMacOs ? dockMetrics.macTitlebarHeight : 0.0;
    final dockedHeaderTopPad = math.max(0.0, dockMetrics.headerTopOffset - dockedMacBarH);

    _ensureScopedCounters(
      sessions: state.sessions,
      workspaces: state.workspaces,
      sidebarWorkspaceFilter: state.sidebarWorkspaceFilter,
    );
    _ensureFlatItems(
      sessions: state.sessions,
      workspaces: state.workspaces,
      sessionBranches: state.sessionBranches,
      sidebarWorkspaceFilter: state.sidebarWorkspaceFilter,
      searchQuery: state.searchQuery,
      searchSnippets: state.searchSnippets,
      filter: state.filter,
      groupMode: state.sessionGroupMode,
      activeSessionId: state.activeSessionId,
    );
    final flatItems = _cachedFlatItems;
    final ungroupedWithCwdCount = _cachedUngroupedWithCwdCount;
    final allVisibleSessionIds = _cachedVisibleSessionIds;
    final activeGroupKey = state.activeSessionId != null
        ? _cachedGroupKeyBySessionId[state.activeSessionId!]
        : null;

    if (_selectedIds.isNotEmpty) {
      _selectedIds.removeWhere((id) => !allVisibleSessionIds.contains(id));
    }

    final host = state.activeHost;
    final localStep = state.localStep;
    final dockHasAction = widget.isTabletDocked;
    final chipWsItem = _cachedChipWsItem;
    final crossWorkspacePendingCount = _cachedCrossWorkspacePendingCount;
    final hasPending = _cachedScopedHasPending;

    final content = Column(
      children: [
        if (GrassBagAppleNativeUi.isMacOs && dockedMacBarH > 0)
          GbMacTitlebarStrip(height: dockedMacBarH),
        // Brand Header: aligned on the EXACT same 44pt vertical baseline (`headerTopOffset`)
        // as the permanently anchored top-left `sidebar.left` button and top-right `sidebar.right`!
        Padding(
          padding: EdgeInsets.fromLTRB(
            (widget.isTabletDocked
                    ? (widget.reserveLeadingToggleSpace ? 66.0 : 14.0)
                    : 16.0) +
                leftInset,
            widget.isTabletDocked
                ? dockedHeaderTopPad
                : (GrassBagAppleNativeUi.isMacOs ? 8.0 : topPad + 10),
            widget.isTabletDocked ? 12.0 : 12.0,
            10,
          ),
          child: SizedBox(
            height: 44,
            child: LayoutBuilder(
              builder: (context, headerBox) {
                final isDocked = widget.isTabletDocked;
                final compactNewChat =
                    (isDocked ? headerBox.maxWidth < 216 : headerBox.maxWidth < 248) ||
                        MediaQuery.textScalerOf(context).scale(12) > 16;
                final iconBtnVisual = isDocked ? 32.0 : 36.0;
                final iconBtnHitW = isDocked ? 34.0 : 44.0;
                final iconBtnHitH = isDocked ? 40.0 : 44.0;
                final actionGap = isDocked ? 6.0 : 10.0;

                return Row(
                  children: [
                    Expanded(
                      child: GestureDetector(
                        onTap: () {
                          FocusScope.of(context).unfocus();
                          if (_listScrollCtrl.hasClients && _listScrollCtrl.offset > 2.0) {
                            GrassBagHaptics.selection();
                            if (GrassBagMotion.reduceMotion(context)) {
                              _listScrollCtrl.jumpTo(0.0);
                            } else {
                              unawaited(
                                _listScrollCtrl.animateTo(
                                  0.0,
                                  duration: const Duration(milliseconds: 240),
                                  curve: Curves.easeOutCubic,
                                ),
                              );
                            }
                          }
                        },
                        behavior: HitTestBehavior.opaque,
                        child: Row(
                          children: [
                            GrassBagMascot(
                              size: isDocked ? (headerBox.maxWidth >= 188.0 ? 24 : 22) : 27,
                            ),
                            SizedBox(width: isDocked ? 7 : 8),
                            Flexible(
                              child: Text(
                                'GrassBag',
                                maxLines: 1,
                                softWrap: false,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: isDocked
                                      ? (headerBox.maxWidth >= 188.0 ? 17.5 : 15.0)
                                      : 16.5,
                                  fontWeight: isDocked && headerBox.maxWidth >= 188.0
                                      ? FontWeight.w700
                                      : FontWeight.w600,
                                  letterSpacing: isDocked && headerBox.maxWidth >= 188.0
                                      ? -0.4
                                      : -0.35,
                                  color: t.text,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    SizedBox(width: isDocked ? 6 : 8),
                    Tooltip(
                      message: state.isTemporaryChat ? '退出临时聊天' : '开启临时聊天',
                      child: GrassBagSpringTap(
                        key: const ValueKey('drawer-temp-chat-btn'),
                        minHitWidth: iconBtnHitW,
                        minHitHeight: iconBtnHitH,
                        onTap: () => unawaited(_toggleTemporaryChatFromDrawer()),
                        flexLift: true,
                        isCircle: true,
                        enablePointerGlow: true,
                        haptic: true,
                        child: Container(
                          width: iconBtnVisual,
                          height: iconBtnVisual,
                          alignment: Alignment.center,
                          decoration: ShapeDecoration(
                            color: state.isTemporaryChat
                                ? t.dusk.withValues(alpha: t.isDark ? 0.22 : 0.14)
                                : (t.isDark
                                    ? Colors.white.withValues(alpha: 0.08)
                                    : Colors.black.withValues(alpha: 0.05)),
                            shape: CircleBorder(
                              side: state.isTemporaryChat
                                  ? BorderSide(
                                      color: t.dusk.withValues(alpha: t.isDark ? 0.45 : 0.32),
                                      width: 0.7,
                                    )
                                  : (state.glassTier == GrassBagGlassTier.solid
                                      ? BorderSide(color: t.sep, width: 0.65)
                                      : BorderSide.none),
                            ),
                          ),
                          child: Icon(
                            state.isTemporaryChat
                                ? CupertinoIcons.eye_slash_fill
                                : CupertinoIcons.eye_slash,
                            size: isDocked ? 14.5 : 15.5,
                            color: state.isTemporaryChat ? t.dusk : t.text2,
                          ),
                        ),
                      ),
                    ),
                    SizedBox(width: actionGap),
                    Tooltip(
                      message: '新对话',
                      child: GrassBagSpringTap(
                        key: const ValueKey('drawer-new-chat-btn'),
                        flexLift: true,
                        borderRadius: 999,
                        enablePointerGlow: true,
                        haptic: true,
                        minHitHeight: iconBtnHitH,
                        minHitWidth: iconBtnHitW,
                        onTap: () => unawaited(_startNewChatFromDrawer()),
                        child: Container(
                          constraints: BoxConstraints(
                            minHeight: isDocked ? 32 : 34,
                            minWidth: compactNewChat ? 32 : 0,
                          ),
                          padding: compactNewChat
                              ? const EdgeInsets.symmetric(horizontal: 8, vertical: 6)
                              : EdgeInsets.symmetric(
                                  horizontal: isDocked ? 10 : 12,
                                  vertical: isDocked ? 6 : 6,
                                ),
                          decoration: ShapeDecoration(
                            color: t.primary,
                            shape: const StadiumBorder(),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              Icon(
                                CupertinoIcons.square_pencil,
                                size: isDocked ? 14.0 : 14.5,
                                color: t.onPrimary,
                              ),
                              if (!compactNewChat) ...[
                                SizedBox(width: isDocked ? 4 : 5),
                                Text(
                                  '新对话',
                                  maxLines: 1,
                                  softWrap: false,
                                  style: TextStyle(
                                    fontSize: isDocked ? 12 : 12,
                                    fontWeight: FontWeight.w600,
                                    color: t.onPrimary,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),

        // Unified Search Bar: clean 13pt Apple sidebar search capsule on Pad,
        // untouched Liquid Glass pill search bar on Phone!
        Padding(
          padding: EdgeInsets.fromLTRB(
            (widget.isTabletDocked
                    ? GrassBagPageTransitionsBuilder.kPadSidebarInnerPadding
                    : 14.0) +
                leftInset,
            2,
            widget.isTabletDocked
                ? GrassBagPageTransitionsBuilder.kPadSidebarInnerPadding
                : 14,
            10,
          ),
          child: ValueListenableBuilder<bool>(
            valueListenable: _searchFocused,
            builder: (_, searchFocused, __) {
              final showCancel = searchFocused || state.searchQuery.trim().isNotEmpty;
              return Row(
                children: [
                  Expanded(
                    child: Focus(
                      onFocusChange: (focused) => _searchFocused.value = focused,
                      child: Stack(
                        alignment: Alignment.centerRight,
                        children: [
                          if (widget.isTabletDocked)
                            GrassBagFresnelGlassSurface(
                              key: const ValueKey('pad-sidebar-search-surface'),
                              isPill: false,
                              borderRadius:
                                  GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius,
                              innerWell: true,
                              elevated: false,
                              paintTopSheen: false,
                              height: 38,
                              tintColor: t.isDark
                                  ? Colors.white.withValues(alpha: 0.085)
                                  : Colors.black.withValues(alpha: 0.06),
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                              child: Row(
                                children: [
                                  Icon(
                                    CupertinoIcons.search,
                                    size: 14.5,
                                    color: t.text2.withValues(alpha: 0.8),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: CupertinoTextField(
                                      controller: _searchCtrl,
                                      placeholder: '搜索对话',
                                      placeholderStyle: TextStyle(
                                        fontSize: 13.8,
                                        color: t.text3.withValues(alpha: 0.9),
                                      ),
                                      style: TextStyle(
                                        fontSize: 13.8,
                                        color: t.text,
                                      ),
                                      decoration: null,
                                      padding: const EdgeInsets.symmetric(vertical: 7),
                                      onChanged: ctrl.setSearchQuery,
                                      onSubmitted: (val) {
                                        FocusScope.of(context).unfocus();
                                        ctrl.setSearchQuery(val);
                                      },
                                    ),
                                  ),
                                  if (state.searchQuery.trim().isNotEmpty)
                                    GestureDetector(
                                      onTap: () {
                                        _searchCtrl.clear();
                                        ctrl.setSearchQuery('');
                                      },
                                      behavior: HitTestBehavior.opaque,
                                      child: Padding(
                                        padding: const EdgeInsets.only(left: 6),
                                        child: Icon(
                                          CupertinoIcons.xmark_circle_fill,
                                          size: 15,
                                          color: t.text3.withValues(alpha: 0.85),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            )
                          else
                            GrassBagGlassSearchBar(
                              controller: _searchCtrl,
                              placeholder: '搜索对话',
                              tier: state.glassTier,
                              insideGlass: true,
                              onChanged: ctrl.setSearchQuery,
                              onSubmitted: (val) {
                                FocusScope.of(context).unfocus();
                                ctrl.setSearchQuery(val);
                              },
                            ),
                          if (state.searchingSessions && state.searchQuery.trim().isNotEmpty)
                            Positioned(
                              right: 40,
                              child: IgnorePointer(
                                child: GrassBagActivityIndicator(radius: 6, color: t.primary),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  AnimatedSize(
                    duration: GrassBagMotion.duration(
                      context,
                      const Duration(milliseconds: 170),
                    ),
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.centerRight,
                    child: !showCancel
                        ? const SizedBox.shrink()
                        : Padding(
                            padding: const EdgeInsets.only(left: 8),
                            child: GrassBagSpringTap(
                              pressedScale: 0.92,
                              enablePointerGlow: false,
                              haptic: true,
                              minHitHeight: 36,
                              onTap: () {
                                _searchCtrl.clear();
                                ctrl.setSearchQuery('');
                                FocusScope.of(context).unfocus();
                                _searchFocused.value = false;
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                                child: Text(
                                  '取消',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: t.primary,
                                  ),
                                ),
                              ),
                            ),
                          ),
                  ),
                ],
              );
            },
          ),
        ),

        // Horizontal Editorial Filter Pills with workspace-scoped live counts & right-edge fade cue
        Builder(
          builder: (_) {
            final runningCnt = _cachedScopedRunningCount;
            final pendingCnt = _cachedScopedPendingCount;
            final unreadCnt = _cachedScopedUnreadCount;
            String chipLabel(SessionFilter f) {
              return switch (f) {
                SessionFilter.running when runningCnt > 0 => '${f.label} $runningCnt',
                SessionFilter.pending when pendingCnt > 0 => '${f.label} $pendingCnt',
                SessionFilter.unread when unreadCnt > 0 => '${f.label} $unreadCnt',
                _ => f.label,
              };
            }
            // Pure-Alpha `ShaderMask(BlendMode.dstIn)` right-edge dissolve prevents harsh
            // horizontal text clipping while extra trailing padding keeps the final chip
            // 100% crisp when scrolled to the end.
            return ShaderMask(
              blendMode: BlendMode.dstIn,
              shaderCallback: (rect) {
                final w = rect.width;
                final fadeStart = w > 48 ? ((w - 24.0) / w).clamp(0.76, 0.95) : 0.88;
                return LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  colors: const [Colors.white, Colors.white, Colors.transparent],
                  stops: [0.0, fadeStart, 1.0],
                ).createShader(rect);
              },
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                physics: const BouncingScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(14, 0, 26, 10),
                child: Row(
                  children: [
                    for (final f in SessionFilter.values) ...[
                      _FilterChipPill(
                        label: chipLabel(f),
                        active: state.filter == f,
                        showWarnDot: f == SessionFilter.pending && hasPending && state.filter != f,
                        onTap: () => ctrl.setFilter(f),
                      ),
                      if (f != SessionFilter.values.last) const SizedBox(width: 6),
                    ],
                  ],
                ),
              ),
            );
          },
        ),

        // Workspace filter and grouping controls share the drawer's actual width.
        GrassBagSmoothDisclosure(
          expanded: crossWorkspacePendingCount > 0,
          fade: false,
          child: crossWorkspacePendingCount <= 0
              ? const SizedBox.shrink()
              : Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 6),
                  child: GrassBagSpringTap(
                    haptic: true,
                    onTap: () {
                      ctrl.setSidebarWorkspaceFilter(null);
                      ctrl.setFilter(SessionFilter.pending);
                    },
                    child: GrassBagFresnelGlassSurface(
                      borderRadius: 12,
                      innerWell: true,
                      elevated: false,
                      paintTopSheen: false,
                      interactive: true,
                      tintColor: t.warnSoft,
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      child: Row(
                        children: [
                          GrassBagStatusDot(size: 6.5, color: t.warn, pulsing: true),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              '其他工作区有 $crossWorkspacePendingCount 个对话待确认',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w600,
                                fontFeatures: const [FontFeature.tabularFigures()],
                                color: t.warn,
                              ),
                            ),
                          ),
                          Text(
                            '查看 ›',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w700,
                              color: t.warn,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
        ),
        ValueListenableBuilder<bool>(
          valueListenable: _searchFocused,
          builder: (_, searchFocused, child) => GrassBagSmoothDisclosure(
            expanded: widget.isTabletDocked || !searchFocused,
            child: child!,
          ),
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 14, vertical: widget.isTabletDocked ? 4 : 0),
            child: LayoutBuilder(builder: (context, box) {
              // Keep both labels at the user's font size. Lose decorative
              // icons first; the grouping tooltip stays on its icon at the
              // smallest widths. Base this on the drawer, not the screen.
              final hit = widget.isTabletDocked ? 40.0 : 48.0;
              final scale = MediaQuery.textScalerOf(context);
              final labels = scale.scale(12.2) * 5 + scale.scale(11.5) * 3;
              // Spacing, both pills' padding, workspace disclosure and a
              // small allowance for glyph rounding. Icons use 36 more.
              final compact = box.maxWidth < labels + hit + 96;
              final iconOnly = box.maxWidth < labels + hit + 54;
              return Row(
                children: [
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: GrassBagSpringTap(
                        enablePointerGlow: false,
                        minHitHeight: hit,
                        haptic: true,
                        onTap: () => showWorkspaceSheet(context, ref, forSidebarFilter: true),
                        child: GrassBagFresnelGlassSurface(
                          isPill: true,
                          innerWell: true,
                          elevated: false,
                          paintTopSheen: false,
                          interactive: true,
                          tintColor: state.sidebarWorkspaceFilter != null ? t.primarySoft : null,
                          padding: EdgeInsets.fromLTRB(
                            compact ? 7 : 10,
                            4.5,
                            state.sidebarWorkspaceFilter != null ? 4 : compact ? 6 : 9,
                            4.5,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              if (!compact) ...[
                                Icon(
                                  state.sidebarWorkspaceFilter != null
                                      ? CupertinoIcons.folder_fill
                                      : CupertinoIcons.square_stack_3d_down_right,
                                  size: 13.5,
                                  color: state.sidebarWorkspaceFilter != null ? t.primary : t.text2,
                                ),
                                const SizedBox(width: 5),
                              ],
                              Flexible(
                                child: Text(
                                  chipWsItem?.name ?? state.sidebarWorkspaceFilter ?? '全部工作区',
                                  maxLines: state.sidebarWorkspaceFilter == null ? 2 : 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.2,
                                    fontWeight: state.sidebarWorkspaceFilter != null
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                    color: state.sidebarWorkspaceFilter != null ? t.primary : t.text2,
                                  ),
                                ),
                              ),
                              if (state.sidebarWorkspaceFilter != null) ...[
                                const SizedBox(width: 4),
                                Tooltip(
                                  message: '清除工作区筛选',
                                  child: GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () {
                                      HapticFeedback.selectionClick();
                                      ctrl.setSidebarWorkspaceFilter(null);
                                    },
                                    child: SizedBox(
                                      width: 30,
                                      height: 28,
                                      child: Center(
                                        child: Container(
                                          width: 18,
                                          height: 18,
                                          decoration: BoxDecoration(
                                            color: t.primary.withValues(alpha: t.isDark ? 0.24 : 0.16),
                                            shape: BoxShape.circle,
                                          ),
                                          child: Icon(CupertinoIcons.xmark, size: 10, color: t.primary),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ] else ...[
                                const SizedBox(width: 3),
                                Icon(CupertinoIcons.chevron_down, size: 10.5, color: t.text3),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Tooltip(
                        message: state.sessionGroupMode == SessionGroupMode.workspace
                            ? '当前按目录分组，点击切换按时间'
                            : '当前按时间分组，点击切换按目录',
                        child: GrassBagSpringTap(
                          pressedScale: 0.9,
                          haptic: true,
                          minHitWidth: hit,
                          minHitHeight: hit,
                          onTap: () => ctrl.setSessionGroupMode(
                            state.sessionGroupMode == SessionGroupMode.workspace
                                ? SessionGroupMode.date
                                : SessionGroupMode.workspace,
                          ),
                          child: GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            elevated: false,
                            paintTopSheen: false,
                            interactive: true,
                            padding: const EdgeInsets.symmetric(horizontal: 8.5, vertical: 5),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (!compact || iconOnly)
                                  Icon(
                                    state.sessionGroupMode == SessionGroupMode.workspace
                                        ? CupertinoIcons.folder
                                        : CupertinoIcons.clock,
                                    size: iconOnly ? 17 : 13.5,
                                    color: t.primary,
                                  ),
                                if (!compact) const SizedBox(width: 4),
                                if (!iconOnly)
                                  Text(
                                    state.sessionGroupMode == SessionGroupMode.workspace
                                        ? '按目录'
                                        : '按时间',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w600,
                                      color: t.text2,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Tooltip(
                        message: _multiSelectMode ? '退出多选' : '批量多选',
                        child: GrassBagSpringTap(
                          pressedScale: 0.9,
                          haptic: true,
                          minHitWidth: hit,
                          minHitHeight: hit,
                          onTap: () => setState(() {
                            if (!_multiSelectMode) {
                              _multiSelectMode = true;
                              _selectedIds.clear();
                              if (_collapsedGroups.isNotEmpty) {
                                _collapsedBeforeMultiSelect = Set<String>.of(_collapsedGroups);
                                _collapsedGroups.clear();
                                _collapsedGroupsVersion++;
                              }
                            } else {
                              _exitMultiSelectRestoringCollapsed();
                            }
                          }),
                          child: SizedBox(
                            width: 38,
                            height: 38,
                            child: Center(
                              child: Icon(
                                _multiSelectMode
                                    ? CupertinoIcons.checkmark_circle_fill
                                    : CupertinoIcons.checkmark_circle,
                                size: 16,
                                color: _multiSelectMode ? t.primary : t.text2,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              );
            }),
          ),
        ),
        GrassBagSmoothDisclosure(
          expanded: state.sessionGroupMode == SessionGroupMode.workspace &&
              ungroupedWithCwdCount > 0 &&
              state.connectionPhase == ConnectionPhase.connected,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 2, 14, 6),
            child: GrassBagSpringTap(
              onTap: () {
                if (ref.read(appProvider).activeHostId != state.activeHostId) return;
                _drawerActionGen++;
                ctrl.organizeWorkspacesByCwd();
              },
              pressedScale: 0.98,
              haptic: true,
              child: GrassBagFresnelGlassSurface(
                borderRadius: 13,
                innerWell: true,
                elevated: false,
                paintTopSheen: false,
                tintColor: t.primarySoft,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                child: Row(
                  children: [
                    Icon(CupertinoIcons.folder_badge_plus, size: 13.5, color: t.primary),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        '将 $ungroupedWithCwdCount 条对话按文件夹归组为工作区',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: t.primary),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        GrassBagSmoothDisclosure(
          expanded: _multiSelectMode,
          child: Builder(
            builder: (_) {
              final allVisibleIds = allVisibleSessionIds;
              final allSelected =
                  allVisibleIds.isNotEmpty && allVisibleIds.every(_selectedIds.contains);
              return Padding(
                padding: const EdgeInsets.fromLTRB(14, 4, 14, 6),
                child: GrassBagFresnelGlassSurface(
                  borderRadius: 16,
                  innerWell: true,
                  elevated: false,
                  paintTopSheen: false,
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  child: Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    alignment: WrapAlignment.spaceBetween,
                    children: [
                    Text(
                      _selectedIds.isEmpty ? '请选择要操作的对话' : '已选 ${_selectedIds.length} 项',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.text2),
                    ),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (allVisibleIds.isNotEmpty)
                          GrassBagSpringTap(
                            enablePointerGlow: false,
                            haptic: true,
                            onTap: () {
                              setState(() {
                                if (allSelected) {
                                  _selectedIds.clear();
                                } else {
                                  _selectedIds
                                    ..clear()
                                    ..addAll(allVisibleIds);
                                }
                              });
                            },
                            child: GrassBagFresnelGlassSurface(
                              isPill: true,
                              innerWell: true,
                              elevated: false,
                              paintTopSheen: false,
                              interactive: false,
                              tintColor: t.primarySoft,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              child: Text(
                                allSelected ? '全不选' : '全选',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w600,
                                  color: t.primary,
                                ),
                              ),
                            ),
                          ),
                        if (_selectedIds.isNotEmpty) ...[
                          GrassBagSpringTap(
                            enablePointerGlow: false,
                            haptic: true,
                            onTap: () {
                              if (ref.read(appProvider).activeHostId != state.activeHostId) return;
                              _drawerActionGen++;
                              final ids = Set<String>.of(_selectedIds);
                              final targetArchived = state.filter != SessionFilter.archived;
                              ctrl.archiveSessionsBatch(ids, archived: targetArchived);
                              setState(_exitMultiSelectRestoringCollapsed);
                            },
                            child: GrassBagFresnelGlassSurface(
                              isPill: true,
                              innerWell: true,
                              elevated: false,
                              paintTopSheen: false,
                              interactive: false,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              child: Text(
                                state.filter == SessionFilter.archived ? '还原' : '归档',
                                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.text),
                              ),
                            ),
                          ),
                          GrassBagSpringTap(
                            enablePointerGlow: false,
                            haptic: true,
                            onTap: () async {
                              final hostIdBefore = ref.read(appProvider).activeHostId;
                              final hostGenBefore = _hostSwitchGen;
                              final actionGen = ++_drawerActionGen;
                              final ids = Set<String>.of(_selectedIds);
                              final kernelShortName =
                                  ref.read(appProvider).kernel.descriptor.effectiveShortName;
                              final ok = await showGrassBagConfirmDialog(
                                context,
                                title: '删除已选 ${ids.length} 条对话？',
                                message: '删除后所选对话历史将从当前 $kernelShortName 主机永久移除，不可恢复。',
                                confirmLabel: '删除 (${ids.length})',
                                isDestructive: true,
                              );
                              if (!ok ||
                                  !mounted ||
                                  _drawerActionGen != actionGen ||
                                  _hostSwitchGen != hostGenBefore ||
                                  ref.read(appProvider).activeHostId != hostIdBefore) {
                                return;
                              }
                              final existingIds = {
                                for (final item in ref.read(appProvider).sessions) item.id,
                              };
                              final validIds = ids.intersection(existingIds);
                              if (validIds.isNotEmpty) {
                                ctrl.deleteSessionsBatch(validIds);
                              }
                              setState(_exitMultiSelectRestoringCollapsed);
                            },
                            child: GrassBagFresnelGlassSurface(
                              isPill: true,
                              innerWell: true,
                              elevated: false,
                              paintTopSheen: false,
                              interactive: false,
                              tintColor: t.errSoft,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              child: Text('删除', style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: t.err)),
                            ),
                          ),
                        ],
                        GrassBagSpringTap(
                          key: const ValueKey('drawer-multiselect-cancel-btn'),
                          enablePointerGlow: false,
                          haptic: true,
                          onTap: () => setState(_exitMultiSelectRestoringCollapsed),
                          child: GrassBagFresnelGlassSurface(
                            isPill: true,
                            innerWell: true,
                            elevated: false,
                            paintTopSheen: false,
                            interactive: false,
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            child: Text(
                              '完成',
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
                  ],
                ),
                ),
              );
            },
          ),
        ),

        // Compact Pending Inbox entry (consolidates pending approvals, questions, failed jobs, & unsent drafts!)
        Builder(
          builder: (inboxCtx) {
            final inboxCount = ref.watch(appProvider.select((s) => s.pendingInboxCount));
            return GrassBagSmoothDisclosure(
              expanded: inboxCount > 0,
              fade: false,
              child: inboxCount <= 0
                  ? const SizedBox.shrink()
                  : Padding(
              padding: const EdgeInsets.fromLTRB(14, 2, 14, 8),
              child: GrassBagSpringTap(
                key: const ValueKey('drawer-pending-inbox-btn'),
                pressedScale: 0.985,
                borderRadius: 16,
                enablePointerGlow: false,
                haptic: true,
                onTap: () {
                  widget.onCloseDrawer?.call();
                  unawaited(
                    showPendingInboxSheet(
                      inboxCtx,
                      ref,
                      onOpenHosts: widget.onOpenHostsSettings,
                    ),
                  );
                },
                child: GrassBagFresnelGlassSurface(
                  borderRadius: 16,
                  innerWell: true,
                  elevated: false,
                  paintTopSheen: false,
                  interactive: true,
                  tintColor: t.warnSoft,
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                  child: Row(
                    children: [
                      Icon(CupertinoIcons.tray_fill, size: 15, color: t.warn),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '待处理收件箱',
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: t.text,
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: t.warn.withValues(alpha: t.isDark ? 0.28 : 0.16),
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Text(
                          '$inboxCount 项',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: t.warn,
                          ),
                        ),
                      ),
                      const SizedBox(width: 3),
                      Icon(CupertinoIcons.chevron_right, size: 12, color: t.text3),
                    ],
                  ),
                ),
              ),
            ),
            );
          },
        ),

        // Compact offline / auth banner when cached sessions are still displayed
        GrassBagSmoothDisclosure(
          expanded: localStep == null && flatItems.isNotEmpty &&
              (state.connectionPhase == ConnectionPhase.needsAuth ||
                  host.needsAuth ||
                  state.connectionPhase == ConnectionPhase.error ||
                  state.connectionPhase == ConnectionPhase.disconnected),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 2, 14, 6),
            child: GrassBagSpringTap(
              pressedScale: 0.985,
              borderRadius: 16,
              haptic: true,
              onTap: () {
                if (state.connectionPhase == ConnectionPhase.needsAuth || host.needsAuth) {
                  showRemoteHostAuthSheet(context, ref, host);
                } else {
                  ctrl.probeAndRefreshHost(state.activeHostId);
                }
              },
              child: GrassBagFresnelGlassSurface(
                borderRadius: 16,
                innerWell: true,
                elevated: false,
                paintTopSheen: false,
                tintColor: (state.connectionPhase == ConnectionPhase.needsAuth || host.needsAuth)
                    ? t.primarySoft
                    : t.warnSoft,
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                child: Row(
                  children: [
                    Icon(
                      (state.connectionPhase == ConnectionPhase.needsAuth || host.needsAuth)
                          ? CupertinoIcons.lock_shield_fill
                          : CupertinoIcons.wifi_exclamationmark,
                      size: 13.5,
                      color: (state.connectionPhase == ConnectionPhase.needsAuth || host.needsAuth)
                          ? t.primary
                          : t.warn,
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        (state.connectionPhase == ConnectionPhase.needsAuth || host.needsAuth)
                            ? '当前展示缓存会话 · 点击完成授权'
                            : '当前处于离线缓存视图 · 点击重试连接',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: (state.connectionPhase == ConnectionPhase.needsAuth || host.needsAuth)
                              ? t.primary
                              : t.warn,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),

        // Whisper-light pure-alpha optical breath between sticky controls and session history
        // (zero harsh full-width divider bar!).
        Padding(
          padding: const EdgeInsets.fromLTRB(32, 5, 32, 2),
          child: Container(
            height: 0.5,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  Colors.transparent,
                  (t.isDark ? Colors.white : t.primary).withValues(alpha: t.isDark ? 0.11 : 0.10),
                  Colors.transparent,
                ],
                stops: const [0.0, 0.5, 1.0],
              ),
            ),
          ),
        ),

        // Let history scroll under the filter controls without painting a hard line.
        Expanded(
          child: NotificationListener<ScrollStartNotification>(
            onNotification: (n) {
              if (n.dragDetails != null) {
                _SessionListRowState.closeAnyOpenSwipe();
              }
              return false;
            },
            child: CustomScrollView(
              controller: _listScrollCtrl,
              key: PageStorageKey<String>(
                'sessions-drawer-${state.activeHostId}-${state.sessionGroupMode.name}',
              ),
              cacheExtent: 700,
              physics: const BouncingScrollPhysics(
                parent: AlwaysScrollableScrollPhysics(),
              ),
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              slivers: [
              CupertinoSliverRefreshControl(
                onRefresh: () => ctrl.refreshSessionsList(silent: true),
              ),
              if (flatItems.isNotEmpty && localStep != null)
                SliverToBoxAdapter(
                  child: _LocalDrawerStatus(
                    step: localStep,
                    tier: state.glassTier,
                    docked: dockHasAction,
                    cached: true,
                  ),
                ),
              if (flatItems.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Builder(
                    builder: (_) {
                      final isSyncingSessions = state.sessions.isEmpty &&
                          (state.loadingSessions ||
                              state.connectionPhase == ConnectionPhase.connecting ||
                              state.connectionPhase == ConnectionPhase.reconnecting ||
                              state.connectionPhase == ConnectionPhase.bootstrapping);
                      final isSearching = !isSyncingSessions &&
                          state.searchingSessions &&
                          state.searchQuery.trim().isNotEmpty;
                      final isNeedsAuth = state.sessions.isEmpty &&
                          (state.connectionPhase == ConnectionPhase.needsAuth || host.needsAuth);
                      final isConnectError = !isNeedsAuth &&
                          state.sessions.isEmpty &&
                          (state.connectionPhase == ConnectionPhase.error ||
                              state.connectionPhase == ConnectionPhase.disconnected);
                      final isAllArchived = !isSyncingSessions &&
                          !isSearching &&
                          state.sessions.isNotEmpty &&
                          state.sessions.every((s) => s.archived) &&
                          state.filter == SessionFilter.all &&
                          state.searchQuery.trim().isEmpty &&
                          state.sidebarWorkspaceFilter == null;
                      return ValueListenableBuilder<bool>(
                        valueListenable: _searchFocused,
                        builder: (_, focused, emptyChild) => focused
                            ? _FocusedSearchInsetPadding(child: emptyChild!)
                            : emptyChild!,
                        child: Center(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
                            child: Builder(
                              builder: (_) {
                                if (localStep != null && state.sessions.isEmpty) {
                                  return _LocalDrawerStatus(
                                    step: localStep,
                                    tier: state.glassTier,
                                    docked: dockHasAction,
                                  );
                                }
                                Widget buildEmptyPill({
                                  required String label,
                                  required VoidCallback onTap,
                                  bool primary = false,
                                }) {
                                  if (primary) {
                                    return GrassBagPrimaryGlassButton(
                                      label: label,
                                      height: 34,
                                      padding: const EdgeInsets.symmetric(horizontal: 15),
                                      tier: state.glassTier,
                                      insideGlass: true,
                                      onTap: onTap,
                                    );
                                  }
                                  return GrassBagSecondaryGlassButton(
                                    label: label,
                                    height: 34,
                                    padding: const EdgeInsets.symmetric(horizontal: 14),
                                    tier: state.glassTier,
                                    insideGlass: true,
                                    onTap: onTap,
                                  );
                                }
                                return Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    SizedBox(
                                      height: 38,
                                      child: Center(
                                        child: (isSyncingSessions || isSearching)
                                            ? GrassBagActivityIndicator(radius: 11, color: t.primary)
                                            : Icon(
                                                isNeedsAuth
                                                    ? CupertinoIcons.lock_shield_fill
                                                    : isConnectError
                                                        ? CupertinoIcons.wifi_exclamationmark
                                                        : (state.sessions.isEmpty
                                                            ? CupertinoIcons.sparkles
                                                            : CupertinoIcons.chat_bubble_2),
                                                size: 30,
                                                color: isNeedsAuth
                                                    ? (t.isDark ? t.primaryHi : t.primary)
                                                    : isConnectError
                                                        ? t.err
                                                        : t.text3.withValues(alpha: 0.78),
                                              ),
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                    Text(
                                      isSyncingSessions
                                          ? '正在同步「${host.name}」的对话…'
                                          : isSearching
                                              ? '正在全文检索对话…'
                                              : isNeedsAuth
                                                  ? '「${host.name}」等待一次授权'
                                                  : isConnectError
                                                      ? '无法连接到「${host.name}」'
                                                      : isAllArchived
                                                          ? '全部对话均已归档'
                                                          : (state.sessions.isEmpty
                                                              ? '还没有历史对话'
                                                              : (state.searchQuery.trim().isNotEmpty ||
                                                                      state.sidebarWorkspaceFilter != null
                                                                  ? '没有找到匹配对话'
                                                                  : switch (state.filter) {
                                                                      SessionFilter.pending => '暂无待确认审批',
                                                                      SessionFilter.running => '暂无运行中对话',
                                                                      SessionFilter.unread => '暂无未读对话',
                                                                      SessionFilter.archived => '暂无归档对话',
                                                                      SessionFilter.all => '没有找到匹配对话',
                                                                    })),
                                      textAlign: TextAlign.center,
                                      style: TextStyle(
                                        fontSize: 14.5,
                                        fontWeight: FontWeight.w600,
                                        letterSpacing: -0.2,
                                        color: t.text,
                                      ),
                                    ),
                                    const SizedBox(height: 5),
                                    Text(
                                      isSyncingSessions
                                          ? '正在拉取最新会话列表与工作区目录'
                                          : isSearching
                                              ? '正在匹配标题与历史消息内容'
                                              : isNeedsAuth
                                                  ? '主机已连通，粘贴启动链接或完成网页登录后 30 天内免填 Token'
                                                  : isConnectError
                                                      ? (host.lastError?.isNotEmpty == true
                                                          ? host.lastError!
                                                          : '请检查主机地址、网络连通性或电脑端是否已开启局域网访问')
                                                      : isAllArchived
                                                          ? '可切换到「已归档」查看历史会话，或直接开始新对话'
                                                          : (state.sessions.isEmpty
                                                              ? '发送首条消息，自动创建并按工作区归类'
                                                              : (state.searchQuery.trim().isNotEmpty ||
                                                                      state.sidebarWorkspaceFilter != null
                                                                  ? '尝试更改搜索关键词或切换到其他筛选分类'
                                                                  : switch (state.filter) {
                                                                      SessionFilter.pending =>
                                                                        '当助手请求执行命令或修改文件时会在此提醒',
                                                                      SessionFilter.running =>
                                                                        '正在后台生成或执行任务的对话会自动出现在此处',
                                                                      SessionFilter.unread => '所有历史对话均已查看完毕',
                                                                      SessionFilter.archived =>
                                                                        '可在对话「···」菜单中归档不再常用的会话',
                                                                      SessionFilter.all =>
                                                                        '尝试更改搜索关键词或切换到其他筛选分类',
                                                                    })),
                                      textAlign: TextAlign.center,
                                      maxLines: 3,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 12, height: 1.45, color: t.text3),
                                    ),
                                    const SizedBox(height: 16),
                                    if (isNeedsAuth)
                                      buildEmptyPill(
                                        label: '立即授权',
                                        primary: true,
                                        onTap: () => showRemoteHostAuthSheet(context, ref, host),
                                      )
                                    else if (isConnectError)
                                      Wrap(
                                        alignment: WrapAlignment.center,
                                        spacing: 8,
                                        runSpacing: 8,
                                        children: [
                                          buildEmptyPill(
                                            label: '重新连接',
                                            primary: true,
                                            onTap: () => ctrl.probeAndRefreshHost(state.activeHostId),
                                          ),
                                          buildEmptyPill(
                                            label: '主机设置',
                                            onTap: () {
                                              widget.onCloseDrawer?.call();
                                              widget.onOpenHostsSettings();
                                            },
                                          ),
                                        ],
                                      )
                                    else if (isAllArchived)
                                      Wrap(
                                        alignment: WrapAlignment.center,
                                        spacing: 8,
                                        runSpacing: 8,
                                        children: [
                                          buildEmptyPill(
                                            label: '查看已归档',
                                            primary: true,
                                            onTap: () => ctrl.setFilter(SessionFilter.archived),
                                          ),
                                          buildEmptyPill(
                                            label: '开始新对话',
                                            onTap: () => unawaited(_startNewChatFromDrawer()),
                                          ),
                                        ],
                                      )
                                    else if (!isSyncingSessions &&
                                        !isSearching &&
                                        (state.searchQuery.isNotEmpty ||
                                            state.filter != SessionFilter.all ||
                                            state.sidebarWorkspaceFilter != null))
                                      buildEmptyPill(
                                        label: '重置筛选',
                                        primary: true,
                                        onTap: () {
                                          _searchCtrl.clear();
                                          ctrl.setSearchQuery('');
                                          ctrl.setFilter(SessionFilter.all);
                                          ctrl.setSidebarWorkspaceFilter(null);
                                        },
                                      )
                                    else if (!isSyncingSessions && state.sessions.isEmpty)
                                      Wrap(
                                        alignment: WrapAlignment.center,
                                        spacing: 8,
                                        runSpacing: 8,
                                        children: [
                                          buildEmptyPill(
                                            label: '开始新对话',
                                            primary: true,
                                            onTap: () => unawaited(_startNewChatFromDrawer()),
                                          ),
                                          buildEmptyPill(
                                            label: '刷新',
                                            onTap: () => ctrl.refreshSessionsList(),
                                          ),
                                        ],
                                      ),
                                  ],
                                );
                              },
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                )
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
                  sliver: SliverList.builder(
                    itemCount: flatItems.length,
                    itemBuilder: (ctx, idx) {
                    final item = flatItems[idx];
                    if (item is _SidebarGroupHeader) {
                      final isFirstGroup = idx == 0;
                      final hasActiveSession =
                          activeGroupKey != null && activeGroupKey == item.groupKey;
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (!isFirstGroup) const SizedBox(height: 12),
                          GrassBagSpringTap(
                            pressedScale: 0.985,
                            enablePointerGlow: false,
                            haptic: true,
                            onTap: () => setState(() {
                              if (!_collapsedGroups.add(item.groupKey)) {
                                _collapsedGroups.remove(item.groupKey);
                              }
                              final hostKey = _lastHostId ?? state.activeHostId;
                              _persistedCollapsedByHost[hostKey] = Set<String>.of(_collapsedGroups);
                              _collapsedGroupsVersion++;
                            }),
                            child: Padding(
                              padding: EdgeInsets.fromLTRB(8, isFirstGroup ? 4 : 8, 4, 5),
                              child: ConstrainedBox(
                                constraints: const BoxConstraints(minHeight: 34),
                                child: Row(
                                children: [
                                  AnimatedRotation(
                                    turns: item.collapsed ? 0.0 : 0.25,
                                    duration: GrassBagMotion.duration(
                                      context,
                                      const Duration(milliseconds: 210),
                                    ),
                                    curve: Curves.easeOutCubic,
                                    child: Icon(
                                      CupertinoIcons.chevron_right,
                                      size: 10.5,
                                      color: t.text3.withValues(alpha: 0.85),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  if (item.isWorkspace) ...[
                                    Container(
                                      width: 21,
                                      height: 21,
                                      alignment: Alignment.center,
                                      decoration: ShapeDecoration(
                                        color: (item.isExplicitWorkspace ? t.primary : t.text3)
                                            .withValues(alpha: t.isDark ? 0.16 : 0.10),
                                        shape: RoundedSuperellipseBorder(
                                          borderRadius: BorderRadius.circular(6.5),
                                          side: BorderSide(
                                            color: (item.isExplicitWorkspace ? t.primary : t.text3)
                                                .withValues(alpha: t.isDark ? 0.24 : 0.16),
                                            width: 0.5,
                                          ),
                                        ),
                                      ),
                                      child: Icon(
                                        item.isExplicitWorkspace
                                            ? CupertinoIcons.folder_fill
                                            : CupertinoIcons.folder,
                                        size: 11.5,
                                        color: item.isExplicitWorkspace
                                            ? (t.isDark
                                                ? Color.lerp(t.primary, Colors.white, 0.22)!
                                                : t.primary)
                                            : t.text3,
                                      ),
                                    ),
                                    const SizedBox(width: 7),
                                  ],
                                  Expanded(
                                    child: Text(
                                      item.title,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12.0,
                                        fontWeight: FontWeight.w600,
                                        letterSpacing: -0.1,
                                        color: item.isExplicitWorkspace ? t.text : t.text2,
                                      ),
                                    ),
                                  ),
                                  AnimatedOpacity(
                                    opacity: item.collapsed ? 1.0 : 0.0,
                                    duration: GrassBagMotion.duration(
                                      context,
                                      const Duration(milliseconds: 160),
                                    ),
                                    curve: Curves.easeOutCubic,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (item.pendingCount > 0) ...[
                                          GrassBagStatusDot(size: 6.5, color: t.warn, pulsing: true),
                                          const SizedBox(width: 5),
                                        ],
                                        if (item.runningCount > 0) ...[
                                          GrassBagStatusDot(size: 6.5, color: t.ok, pulsing: true),
                                          const SizedBox(width: 5),
                                        ],
                                        if (item.unreadCount > 0 &&
                                            item.pendingCount == 0 &&
                                            item.runningCount == 0) ...[
                                          Container(
                                            width: 6,
                                            height: 6,
                                            decoration: BoxDecoration(
                                              color: t.primary,
                                              shape: BoxShape.circle,
                                            ),
                                          ),
                                          const SizedBox(width: 5),
                                        ],
                                      ],
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2.0),
                                    decoration: ShapeDecoration(
                                      color: hasActiveSession
                                          ? t.primary.withValues(alpha: t.isDark ? 0.18 : 0.11)
                                          : (t.isDark
                                              ? Colors.white.withValues(alpha: 0.07)
                                              : Colors.black.withValues(alpha: 0.05)),
                                      shape: const StadiumBorder(),
                                    ),
                                    child: Text(
                                      '${item.count}',
                                      style: TextStyle(
                                        fontSize: 10.2,
                                        fontWeight: FontWeight.w600,
                                        fontFeatures: const [FontFeature.tabularFigures()],
                                        color: hasActiveSession
                                            ? (t.isDark ? t.primaryHi : t.primary)
                                            : t.text3,
                                      ),
                                    ),
                                  ),
                                  if (item.isWorkspace && item.groupKey != 'ungrouped') ...[
                                    const SizedBox(width: 2),
                                    Tooltip(
                                      message: '在「${item.title}」新建对话',
                                      child: GrassBagSpringTap(
                                        pressedScale: 0.86,
                                        enablePointerGlow: false,
                                        haptic: true,
                                        onTap: () => unawaited(
                                          _startNewChatFromDrawer(
                                            workspace: (item.dirPath != null && item.dirPath!.isNotEmpty)
                                                ? item.dirPath
                                                : item.title,
                                          ),
                                        ),
                                        child: SizedBox(
                                          width: 32,
                                          height: 32,
                                          child: Center(
                                            child: Icon(
                                              CupertinoIcons.plus,
                                              size: 14.0,
                                              color: t.text2,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                              ),
                            ),
                          ),
                        ],
                      );
                    }
                    final s = item as ChatSessionItem;
                    final snippet = state.searchQuery.trim().isNotEmpty
                        ? state.searchSnippets[s.id]
                        : null;
                    final rowWsLabel = state.sessionGroupMode == SessionGroupMode.date
                        ? ((s.workspaceName != null && s.workspaceName!.trim().isNotEmpty)
                            ? s.workspaceName!.trim()
                            : (s.cwd != null && s.cwd!.trim().isNotEmpty
                                ? _basenamePath(s.cwd!)
                                : ''))
                        : '';
                    final branchMeta = _cachedBranchBadgeBySessionId[s.id];
                    final baseWsLabel = rowWsLabel;
                    final combinedMetaLabel =
                        (branchMeta != null && branchMeta.expanded && branchMeta.originTag != null)
                            ? (baseWsLabel.isNotEmpty
                                ? '${branchMeta.originTag!} · $baseWsLabel'
                                : branchMeta.originTag!)
                            : baseWsLabel;
                    return _SessionListRow(
                      key: ValueKey('row-${s.id}'),
                      session: s,
                      isTabletDocked: widget.isTabletDocked,
                      snippet: snippet,
                      searchQuery: state.searchQuery,
                      workspaceLabel: combinedMetaLabel,
                      branchBadgeLabel: branchMeta == null
                          ? null
                          : (branchMeta.expanded ? '收起分支' : '${branchMeta.count} 分支'),
                      extraPendingApproval: branchMeta?.siblingPending ?? false,
                      extraRunning: branchMeta?.siblingRunning ?? false,
                      extraUnread: branchMeta?.siblingUnread ?? false,
                      onTapBranchBadge: branchMeta == null
                          ? null
                          : () {
                              GrassBagHaptics.selection();
                              setState(() {
                                if (!_expandedBranchRoots.add(branchMeta.rootId)) {
                                  _expandedBranchRoots.remove(branchMeta.rootId);
                                }
                                _expandedBranchRootsVersion++;
                              });
                            },
                      isLoadingActive: widget.isTabletDocked &&
                          s.id == state.activeSessionId &&
                          state.loadingSession,
                      active: s.id == state.activeSessionId,
                      multiSelectMode: _multiSelectMode,
                      selected: _selectedIds.contains(s.id),
                      onTap: () {
                        GrassBagHaptics.selection();
                        _SessionListRowState.closeAnyOpenSwipe();
                        if (_multiSelectMode) {
                          setState(() {
                            if (!_selectedIds.add(s.id)) _selectedIds.remove(s.id);
                          });
                        } else {
                          if (ref.read(appProvider).activeHostId != state.activeHostId) return;
                          _drawerActionGen++;
                          final activeSearchQuery = state.searchQuery.trim();
                          if (activeSearchQuery.isNotEmpty) {
                            ctrl.selectSessionWithSearchHighlight(s.id, activeSearchQuery);
                          } else {
                            ctrl.selectSession(s.id);
                          }
                          widget.onCloseDrawer?.call();
                        }
                      },
                      onTogglePin: () {
                        if (ref.read(appProvider).activeHostId != state.activeHostId) return;
                        _drawerActionGen++;
                        ctrl.togglePinSession(s.id);
                      },
                      onToggleArchive: () {
                        if (ref.read(appProvider).activeHostId != state.activeHostId) return;
                        _drawerActionGen++;
                        ctrl.toggleArchiveSession(s.id);
                      },
                      onRequestDelete: () => unawaited(
                        _confirmAndDeleteSession(
                          context,
                          s,
                          expectedHostId: state.activeHostId,
                          expectedHostGen: _hostSwitchGen,
                        ),
                      ),
                      onMoreActions: (anchor, rect) =>
                          _openSessionActionsSheet(context, s, anchor: anchor, targetRect: rect),
                      glassTier: state.glassTier,
                      longPressMenuBuilder: (ctx) => _buildSessionActionsSpec(ctx, s),
                    );
                      },
                    ),
                  ),
                  // Mount a dedicated leaf ONLY while the drawer search box is focused so
                  // unmounting drops the MediaQuery.viewInsetsOf InheritedElement subscription!
                  SliverToBoxAdapter(
                    child: ValueListenableBuilder<bool>(
                      valueListenable: _searchFocused,
                      builder: (_, focused, __) => focused
                          ? const _FocusedSearchInsetSpacer()
                          : const SizedBox.shrink(),
                    ),
                  ),
              ],
            ),
          ),
        ),

        Padding(
          padding: widget.isTabletDocked
              ? EdgeInsets.fromLTRB(
                  GrassBagPageTransitionsBuilder.kPadSidebarInnerPadding + leftInset,
                  6,
                  GrassBagPageTransitionsBuilder.kPadSidebarInnerPadding,
                  math.max(botInset, GrassBagPageTransitionsBuilder.kPadSidebarInnerPadding),
                )
              : EdgeInsets.fromLTRB(10, 4, 10, botPad > 0 ? botPad + 4 : 10),
          child: LayoutBuilder(
            builder: (context, box) {
              final padHostButtonRadius = GrassBagPageTransitionsBuilder.concentricRadius(
                GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius,
                _kHostCardHorizontalPadding,
              );
              final compact = MediaQuery.sizeOf(context).height < 490 && box.maxWidth >= 230;
              final title = host.name;
              final showMode =
                  !host.isLocal && state.hostIsHealthy && !state.hostIsConnecting && !host.needsAuth;
              final latency = host.latency.trim();
              final connecting = localStep == null
                  ? state.hostIsConnecting
                  : (localStep.transient && localStep != AndroidRuntimeStep.checking) ||
                      localStep.deployingNow;
              final failed = localStep?.failure ?? state.hostHasError;
              final detail = showMode
                  ? [host.bridged ? '增强模式' : '原生直连', if (latency.isNotEmpty) latency].join(' · ')
                  : switch (localStep) {
                      AndroidRuntimeStep.checking => '状态待确认',
                      AndroidRuntimeStep.deploying => '部署中',
                      AndroidRuntimeStep.pausable => '下载中',
                      AndroidRuntimeStep.upgrading || AndroidRuntimeStep.switchingCore => '更新 ${state.kernelShortName} 中',
                      AndroidRuntimeStep.starting => '启动中',
                      AndroidRuntimeStep.connecting => '连接中',
                      AndroidRuntimeStep.reconnect => '连接中断',
                      AndroidRuntimeStep.retry => '启动失败',
                      _ => state.hostStatusLabel,
                    };
              final hostButton = Semantics(
                button: true,
                hint: '切换或管理主机',
                child: GrassBagSpringTap(
                  key: widget.isTabletDocked
                      ? const ValueKey('pad-sidebar-host-button')
                      : null,
                  pressedScale: 0.97,
                  minHitHeight: 48,
                  borderRadius: widget.isTabletDocked ? padHostButtonRadius : 16,
                  haptic: true,
                  onTap: () {
                    _drawerActionGen++;
                    showHostQuickSheet(
                      context,
                      ref,
                      onConnected: () {
                        if (mounted) widget.onCloseDrawer?.call();
                      },
                      onOpenHostSettings: () {
                        widget.onCloseDrawer?.call();
                        widget.onOpenHostsSettings();
                      },
                    );
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                    child: Row(
                      children: [
                        Stack(
                          clipBehavior: Clip.none,
                          children: [
                            Container(
                              width: 34,
                              height: 34,
                              alignment: Alignment.center,
                              decoration: ShapeDecoration(
                                color: t.primary.withValues(alpha: t.isDark ? 0.18 : 0.11),
                                shape: const CircleBorder(),
                              ),
                              child: Icon(
                                state.isActiveHostDesktop
                                    ? CupertinoIcons.desktopcomputer
                                    : CupertinoIcons.device_phone_portrait,
                                size: 16.5,
                                color: t.isDark ? t.primaryHi : t.primary,
                              ),
                            ),
                            Positioned(
                              right: 0,
                              bottom: 0,
                              child: GrassBagStatusDot(
                                size: 10,
                                pulsing: connecting,
                                color: state.hostIsHealthy && localStep == null
                                    ? t.ok
                                    : ((localStep == null && host.needsAuth) || connecting
                                        ? t.primary
                                        : (failed ? t.err : t.text3)),
                                border: Border.all(
                                  color: widget.isTabletDocked
                                      ? t.sidebarDocked
                                      : (t.isDark
                                          ? Color.lerp(t.cardSolid, t.bgTop, 0.45)!.withValues(alpha: 0.92)
                                          : Colors.white.withValues(alpha: 0.92)),
                                  width: 1.5,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Flexible(
                                    child: Text(
                                      title,
                                      key: const ValueKey('drawer-host-name'),
                                      maxLines: compact ? 1 : 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13.8,
                                        fontWeight: FontWeight.w600,
                                        color: t.text,
                                      ),
                                    ),
                                  ),
                                  if (!host.isLocal && host.kernelId != kDefaultKernelId) ...[
                                    const SizedBox(width: 5),
                                    GrassBagKernelBadge(
                                      key: ValueKey('drawer-host-kernel-badge-${host.kernelId}'),
                                      label: KernelRegistry.resolve(host.kernelId)
                                          .descriptor
                                          .effectiveShortName,
                                      compact: true,
                                    ),
                                  ],
                                ],
                              ),
                              const SizedBox(height: 1),
                              Text(
                                // Keep a transfer estimate and its unit together
                                // when Android's larger type wraps the status.
                                localStep == AndroidRuntimeStep.download || localStep == AndroidRuntimeStep.resume
                                    ? detail.replaceFirst(' MB', '\u00a0MB')
                                    : detail,
                                key: const ValueKey('drawer-host-status'),
                                maxLines: compact ? 1 : 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11.8,
                                  color: failed ? t.err : t.text2.withValues(alpha: 0.88),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 6),
                        Icon(CupertinoIcons.chevron_up_chevron_down, size: 12.5, color: t.text3),
                      ],
                    ),
                  ),
                ),
              );
              final features = _FooterIconButton(
                icon: CupertinoIcons.square_grid_2x2_fill,
                label: compact ? null : '功能',
                tooltip: '全部功能',
                isTabletDocked: widget.isTabletDocked,
                onTap: () {
                  widget.onCloseDrawer?.call();
                  widget.onOpenFeatures();
                },
              );
              final settings = _FooterIconButton(
                icon: CupertinoIcons.gear_solid,
                label: compact ? null : '设置',
                tooltip: '设置',
                showBadge: state.localHost.hasLocalUpdates ||
                    (!GrassBagAppleNativeUi.isIosOrIpad && state.hasUnignoredAppUpdate),
                isTabletDocked: widget.isTabletDocked,
                onTap: () {
                  widget.onCloseDrawer?.call();
                  widget.onOpenSettings();
                },
              );
              // Light, airy frosted Apple Liquid Glass footer:
              // On Pad docked sidebar, use `kPadSidebarInnerRadius` (`13pt`) with zero extra inner inset.
              return Padding(
                padding: widget.isTabletDocked
                    ? EdgeInsets.zero
                    : const EdgeInsets.fromLTRB(4, 6, 4, 2),
                child: compact
                    ? Row(children: [Expanded(child: hostButton), features, settings])
                    : Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          GrassBagFresnelGlassSurface(
                            key: widget.isTabletDocked
                                ? const ValueKey('pad-sidebar-host-card')
                                : null,
                            borderRadius: widget.isTabletDocked
                                ? GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius
                                : 18,
                            innerWell: true,
                            elevated: false,
                            paintTopSheen: false,
                            padding: const EdgeInsets.symmetric(
                              horizontal: _kHostCardHorizontalPadding,
                              vertical: 3,
                            ),
                            child: hostButton,
                          ),
                          const SizedBox(height: 8),
                          Row(children: [
                            Expanded(child: features),
                            const SizedBox(width: 8),
                            Expanded(child: settings),
                          ]),
                        ],
                      ),
              );
            },
          ),
        ),
      ],
    );

    if (widget.isTabletDocked) {
      // Authentic Full-Height Flush Apple iPadOS Sidebar (Notes / Mail / Files style):
      // edge-to-edge on top, left & bottom, subtle translucent surface separation,
      // single 0.5px delicate right hairline divider, ZERO floating frame & ZERO drop shadow!
      final effectiveTier = resolveEffectiveGlassTier(context, state.glassTier);
      final highContrast = MediaQuery.maybeHighContrastOf(context) ?? false;
      final reduceTransparency =
          GlassAccessibilityData.of(context).reduceTransparency ||
          effectiveTier == GrassBagGlassTier.solid ||
          highContrast;

      final Color flushBg = reduceTransparency
          ? t.sidebarDocked
          : (t.isDark
              ? t.sidebarDocked.withValues(alpha: 0.56)
              : Colors.white.withValues(alpha: 0.54));
      final dividerColor = GrassBagPageTransitionsBuilder.flushSidebarDividerColor(
        t.isDark,
        highContrast: highContrast,
      );

      return SizedBox(
        width: widget.dockedWidth,
        child: DecoratedBox(
          key: const ValueKey('sessions-flush-docked-sidebar'),
          decoration: BoxDecoration(
            color: flushBg,
            border: Border(
              right: BorderSide(
                color: dividerColor,
                width: highContrast ? 1.0 : 0.5,
              ),
            ),
          ),
          child: RepaintBoundary(child: content),
        ),
      );
    }

    // Phone floating Apple Liquid Glass Drawer:
    // - Liquid & Frosted tiers (non-Kyant): real BackdropFilter(sigma: 16) blur + crystal
    //   translucent GrassBagFresnelGlassSurface so live colorful chat bubbles & code blocks
    //   behind the open drawer glow softly through while foreground titles stay WCAG legible!
    // - Android Kyant Liquid / Solid / High Contrast: native GrassBagGlass sheet platter.
    final effectiveTier = resolveEffectiveGlassTier(context, state.glassTier);
    final highContrast = MediaQuery.highContrastOf(context);
    final reduceTransparency =
        GlassAccessibilityData.of(context).reduceTransparency;
    final useSolidDrawer =
        effectiveTier == GrassBagGlassTier.solid ||
        highContrast ||
        reduceTransparency;
    final useLiveBackdropDrawer =
        !useSolidDrawer &&
        !GrassBagGlassConfig.useKyantLiquidEngine &&
        !GrassBagGlassConfig.supportsNativeShaderBackdrop;
    final Widget drawerSurface;
    if (useLiveBackdropDrawer) {
      final drawerTint = t.isDark
          ? t.cardSolid.withValues(alpha: 0.38)
          : t.cardSolid.withValues(alpha: 0.54);
      drawerSurface = DecoratedBox(
        decoration: ShapeDecoration(
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(28),
          ),
          shadows: t.isDark
              ? const []
              : [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.06),
                    blurRadius: 12,
                    offset: const Offset(0, 4),
                  ),
                ],
        ),
        child: ClipRSuperellipse(
          borderRadius: BorderRadius.circular(28),
          child: BackdropFilter(
            filter: ui.ImageFilter.blur(
              sigmaX: 16,
              sigmaY: 16,
              tileMode: ui.TileMode.clamp,
            ),
            child: GrassBagFresnelGlassSurface(
              borderRadius: 28,
              elevated: false,
              paintTopSheen: false,
              tintColor: drawerTint,
              clipBehavior: Clip.antiAlias,
              child: RepaintBoundary(child: content),
            ),
          ),
        ),
      );
    } else if (useSolidDrawer) {
      drawerSurface = DecoratedBox(
        key: const ValueKey('sessions-phone-solid-drawer'),
        position: DecorationPosition.foreground,
        decoration: ShapeDecoration(
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(28),
            side: highContrast
                ? BorderSide(color: t.sepStrong, width: 1.0)
                : BorderSide.none,
          ),
        ),
        child: GrassBagGlass(
          tier: GrassBagGlassTier.solid,
          borderRadius: 28,
          elevated: false,
          interactiveGlow: false,
          useSheetSettings: true,
          isDialog: false,
          tintColor: t.cardSolid,
          clipBehavior: Clip.antiAlias,
          // Isolate drawer scroll repaints from the outer RenderLiquidGlassLayer!
          child: RepaintBoundary(child: content),
        ),
      );
    } else {
      drawerSurface = GrassBagGlass(
        tier: effectiveTier,
        borderRadius: 28,
        elevated: false,
        interactiveGlow: false,
        useSheetSettings: true,
        isDialog: false,
        clipBehavior: Clip.antiAlias,
        // Isolate drawer scroll repaints from the outer RenderLiquidGlassLayer!
        child: RepaintBoundary(child: content),
      );
    }

    return Padding(
      padding: EdgeInsets.fromLTRB(
        10,
        topInset > 0 ? topInset + 6 : 10,
        10,
        botInset > 0 ? botInset + 6 : 10,
      ),
      child: drawerSurface,
    );
  }
}

class _FilterChipPill extends StatelessWidget {
  const _FilterChipPill({
    required this.label,
    required this.active,
    required this.showWarnDot,
    required this.onTap,
  });

  final String label;
  final bool active;
  final bool showWarnDot;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GrassBagFilterChip(
      label: label,
      selected: active,
      showDot: showWarnDot,
      padding: const EdgeInsets.symmetric(horizontal: 9.5, vertical: 6.5),
      fontSize: 11.5,
      onTap: onTap,
    );
  }
}

class _SessionListRow extends StatefulWidget {
  const _SessionListRow({
    super.key,
    required this.session,
    required this.active,
    required this.onTap,
    required this.onTogglePin,
    required this.onMoreActions,
    this.onToggleArchive,
    this.onRequestDelete,
    this.glassTier = GrassBagGlassTier.liquid,
    this.isTabletDocked = false,
    this.longPressMenuBuilder,
    this.snippet,
    this.searchQuery = '',
    this.workspaceLabel = '',
    this.branchBadgeLabel,
    this.onTapBranchBadge,
    this.extraPendingApproval = false,
    this.extraRunning = false,
    this.extraUnread = false,
    this.isLoadingActive = false,
    this.multiSelectMode = false,
    this.selected = false,
  });

  final ChatSessionItem session;
  final String? snippet;
  final String searchQuery;
  final String workspaceLabel;
  final String? branchBadgeLabel;
  final VoidCallback? onTapBranchBadge;
  final bool extraPendingApproval;
  final bool extraRunning;
  final bool extraUnread;
  final bool isLoadingActive;
  final bool active;
  final VoidCallback onTap;
  final VoidCallback onTogglePin;
  final VoidCallback? onToggleArchive;
  final VoidCallback? onRequestDelete;
  final void Function(Offset? anchor, Rect? targetRect) onMoreActions;
  final GrassBagGlassTier glassTier;
  final bool isTabletDocked;
  final GrassBagLongPressMenuSpec? Function(BuildContext context)? longPressMenuBuilder;
  final bool multiSelectMode;
  final bool selected;

  @override
  State<_SessionListRow> createState() => _SessionListRowState();
}

class _SessionListRowState extends State<_SessionListRow>
    with SingleTickerProviderStateMixin {
  static const double _kSingleActionWidth = 68.0;
  static const double _kRightPinThreshold = 52.0;

  static final ValueNotifier<String?> _activeSwipedSessionId = ValueNotifier<String?>(null);

  /// Closes any currently open swipe tray across the conversation list.
  static bool closeAnyOpenSwipe({bool snap = false}) {
    if (_activeSwipedSessionId.value == null) return false;
    _snapCloseRequested = snap;
    _activeSwipedSessionId.value = null;
    _snapCloseRequested = false;
    return true;
  }

  static bool _snapCloseRequested = false;

  late final SingleSpringController _swipeSpring;
  final ValueNotifier<bool> _pressed = ValueNotifier<bool>(false);
  Timer? _pressDelay;
  Timer? _quickFlash;
  bool _didShowPress = false;
  bool _hovered = false;
  bool _draggingSwipe = false;
  double _rawDragDx = 0.0;
  bool _startedWithLeftTrayOpen = false;
  bool _rightPinArmed = false;
  bool _fullSwipeDeleteArmed = false;

  double get _leftTrayExtent {
    final count =
        (widget.onToggleArchive != null ? 1 : 0) + (widget.onRequestDelete != null ? 1 : 0);
    return count * _kSingleActionWidth;
  }

  double get _fullSwipeDeleteThreshold => _leftTrayExtent + 56.0;

  void _animateSwipeTo(double target, {double velocity = 0.0, bool snap = false}) {
    if (!mounted) return;
    if (snap || GrassBagMotion.reduceMotion(context)) {
      _swipeSpring.setValue(target);
      return;
    }
    _swipeSpring.spring = GlassSpring.snappy(duration: const Duration(milliseconds: 220));
    _swipeSpring.animateTo(target, fromVelocity: velocity);
  }

  void _closeSwipe({bool snap = false}) {
    _draggingSwipe = false;
    _rightPinArmed = false;
    _fullSwipeDeleteArmed = false;
    if (_activeSwipedSessionId.value == widget.session.id) {
      _activeSwipedSessionId.value = null;
    }
    _animateSwipeTo(0.0, snap: snap);
  }

  void _onGlobalSwipedChanged() {
    if (!mounted) return;
    if (_activeSwipedSessionId.value != widget.session.id &&
        _swipeSpring.value.abs() > 0.5 &&
        !_draggingSwipe) {
      _rightPinArmed = false;
      _fullSwipeDeleteArmed = false;
      _animateSwipeTo(0.0, snap: _snapCloseRequested);
    }
  }

  @override
  void initState() {
    super.initState();
    _swipeSpring = SingleSpringController(
      vsync: this,
      spring: GlassSpring.snappy(duration: const Duration(milliseconds: 220)),
      initialValue: 0.0,
    );
    _activeSwipedSessionId.addListener(_onGlobalSwipedChanged);
  }

  @override
  void didUpdateWidget(covariant _SessionListRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.multiSelectMode && !oldWidget.multiSelectMode && _swipeSpring.value.abs() > 0.5) {
      _closeSwipe(snap: true);
    }
  }

  void _schedulePress() {
    if (_draggingSwipe || _swipeSpring.value.abs() > 3.0) return;
    _pressDelay?.cancel();
    _quickFlash?.cancel();
    _didShowPress = false;
    _pressDelay = Timer(const Duration(milliseconds: 85), () {
      if (mounted && !_pressed.value && !_draggingSwipe && _swipeSpring.value.abs() <= 3.0) {
        _didShowPress = true;
        _pressed.value = true;
      }
    });
  }

  void _clearPress() {
    _pressDelay?.cancel();
    _pressDelay = null;
    if (_pressed.value) _pressed.value = false;
  }

  void _flashOnQuickTap() {
    if (_didShowPress) return;
    _pressDelay?.cancel();
    _quickFlash?.cancel();
    _pressed.value = true;
    _quickFlash = Timer(const Duration(milliseconds: 90), () {
      if (mounted) _pressed.value = false;
    });
  }

  double _applyRubberBand(double rawDx) {
    if (_startedWithLeftTrayOpen && rawDx > 0.0) {
      // Closing an already-open left tray: stop cleanly at 0 so a close flick
      // NEVER overshoots into pinning the conversation!
      return 0.0;
    }
    if (rawDx > 0.0) {
      const knee = 60.0;
      if (rawDx <= knee) return rawDx;
      return knee + 30.0 * (1.0 - math.exp(-(rawDx - knee) / 56.0));
    }
    final trayW = _leftTrayExtent;
    if (trayW <= 0.0) {
      return -14.0 * (1.0 - math.exp(rawDx / 36.0));
    }
    final absLeft = -rawDx;
    if (absLeft <= trayW) return rawDx;
    final over = absLeft - trayW;
    return -(trayW + over * 0.46).clamp(0.0, trayW + 96.0);
  }

  void _handleHorizontalDragStart(DragStartDetails _) {
    if (widget.multiSelectMode) return;
    _clearPress();
    if (_activeSwipedSessionId.value != null &&
        _activeSwipedSessionId.value != widget.session.id) {
      _activeSwipedSessionId.value = null;
    }
    _draggingSwipe = true;
    _rawDragDx = _swipeSpring.value;
    _startedWithLeftTrayOpen = _rawDragDx < -12.0;
    _rightPinArmed = _rawDragDx >= _kRightPinThreshold;
    _fullSwipeDeleteArmed = false;
  }

  void _handleHorizontalDragUpdate(DragUpdateDetails d) {
    if (!_draggingSwipe || widget.multiSelectMode) return;
    _rawDragDx += d.delta.dx;
    final mapped = _applyRubberBand(_rawDragDx);

    final nextPinArmed = !_startedWithLeftTrayOpen && mapped >= _kRightPinThreshold;
    if (nextPinArmed != _rightPinArmed) {
      _rightPinArmed = nextPinArmed;
      GrassBagHaptics.selection();
    }

    if (widget.onRequestDelete != null && _leftTrayExtent > 0) {
      final fullThresh = _fullSwipeDeleteThreshold;
      final nextDeleteArmed = !_fullSwipeDeleteArmed
          ? mapped <= -fullThresh
          : mapped <= -(fullThresh - 10.0);
      if (nextDeleteArmed != _fullSwipeDeleteArmed) {
        _fullSwipeDeleteArmed = nextDeleteArmed;
        GrassBagHaptics.boundary();
      }
    }

    _swipeSpring.setValue(mapped);
  }

  void _handleHorizontalDragEnd(DragEndDetails d) {
    if (!_draggingSwipe) return;
    _draggingSwipe = false;
    final cur = _swipeSpring.value;
    final vx = d.primaryVelocity ?? 0.0;

    if (!_startedWithLeftTrayOpen &&
        (cur >= _kRightPinThreshold || (cur >= 22.0 && vx > 360.0))) {
      _rightPinArmed = false;
      _fullSwipeDeleteArmed = false;
      _activeSwipedSessionId.value = null;
      GrassBagHaptics.confirm();
      _animateSwipeTo(0.0, velocity: vx * 0.25);
      widget.onTogglePin();
      return;
    }

    if (_fullSwipeDeleteArmed && widget.onRequestDelete != null) {
      _rightPinArmed = false;
      _fullSwipeDeleteArmed = false;
      _activeSwipedSessionId.value = null;
      GrassBagHaptics.confirm();
      _animateSwipeTo(0.0);
      widget.onRequestDelete!();
      return;
    }

    _rightPinArmed = false;
    _fullSwipeDeleteArmed = false;
    final trayW = _leftTrayExtent;
    final shouldOpenLeftTray = trayW > 0.0 &&
        (cur <= -trayW * 0.35 ||
            (cur < -18.0 && vx < -300.0) ||
            (_startedWithLeftTrayOpen && cur < -trayW * 0.68 && vx <= 260.0));

    if (shouldOpenLeftTray) {
      _activeSwipedSessionId.value = widget.session.id;
      _animateSwipeTo(-trayW, velocity: vx.clamp(-1400.0, 1400.0));
    } else {
      if (_activeSwipedSessionId.value == widget.session.id) {
        _activeSwipedSessionId.value = null;
      }
      _animateSwipeTo(0.0, velocity: vx.clamp(-1400.0, 1400.0));
    }
  }

  void _handleHorizontalDragCancel() {
    if (!_draggingSwipe) return;
    _draggingSwipe = false;
    _rightPinArmed = false;
    _fullSwipeDeleteArmed = false;
    if (_activeSwipedSessionId.value == widget.session.id) {
      _activeSwipedSessionId.value = null;
    }
    _animateSwipeTo(0.0);
  }

  @override
  void dispose() {
    _activeSwipedSessionId.removeListener(_onGlobalSwipedChanged);
    if (_activeSwipedSessionId.value == widget.session.id) {
      _activeSwipedSessionId.value = null;
    }
    _pressDelay?.cancel();
    _quickFlash?.cancel();
    _swipeSpring.dispose();
    _pressed.dispose();
    super.dispose();
  }

  static String _formatRelativeUpdatedAt(int? rawMs) {
    if (rawMs == null || rawMs <= 0) return '';
    final ms = rawMs < 100000000000 ? rawMs * 1000 : rawMs;
    final dt = DateTime.fromMillisecondsSinceEpoch(ms);
    final diff = DateTime.now().difference(dt);
    if (diff.inSeconds < 45) return '刚刚';
    if (diff.inMinutes < 60) return '${diff.inMinutes}分钟前';
    if (diff.inHours < 24) return '${diff.inHours}小时前';
    if (diff.inDays == 1) return '昨天';
    if (diff.inDays < 7) return '${diff.inDays}天前';
    return '${dt.month}/${dt.day}';
  }

  static List<InlineSpan> _highlightQuerySpans(
    String text,
    String rawQuery,
    TextStyle baseStyle,
    Color highlightColor,
  ) {
    final q = rawQuery.trim().toLowerCase();
    if (q.isEmpty) return [TextSpan(text: text, style: baseStyle)];
    final low = text.toLowerCase();
    final spans = <InlineSpan>[];
    var start = 0;
    while (start < text.length) {
      final hit = low.indexOf(q, start);
      if (hit < 0) {
        spans.add(TextSpan(text: text.substring(start), style: baseStyle));
        break;
      }
      if (hit > start) {
        spans.add(TextSpan(text: text.substring(start, hit), style: baseStyle));
      }
      spans.add(
        TextSpan(
          text: text.substring(hit, hit + q.length),
          style: baseStyle.copyWith(
            color: highlightColor,
            fontWeight: FontWeight.w700,
          ),
        ),
      );
      start = hit + q.length;
    }
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final s = widget.session;
    final highlighted = widget.multiSelectMode ? widget.selected : widget.active;
    final cleanSnippet = widget.snippet?.trim() ?? '';
    final showSnippet = cleanSnippet.isNotEmpty && cleanSnippet != s.title.trim();
    final relTime = _formatRelativeUpdatedAt(s.updatedAt);
    final wsLabel = widget.workspaceLabel.trim();
    final showMetaLine = !showSnippet && (relTime.isNotEmpty || wsLabel.isNotEmpty);

    Widget? buildStatusBadge() {
      if (widget.isLoadingActive) {
        return GrassBagActivityIndicator(radius: 5.5, color: t.primary);
      }
      if (s.pendingApproval || widget.extraPendingApproval) {
        return GrassBagFresnelGlassSurface(
          isPill: true,
          innerWell: true,
          elevated: false,
          paintTopSheen: false,
          tintColor: t.warnSoft,
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
          child: Text(
            '待确认',
            style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: t.warn),
          ),
        );
      }
      if (s.running || widget.extraRunning) {
        return GrassBagFresnelGlassSurface(
          isPill: true,
          innerWell: true,
          elevated: false,
          paintTopSheen: false,
          tintColor: t.primarySoft,
          padding: const EdgeInsets.symmetric(horizontal: 6.5, vertical: 2.5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              GrassBagStatusDot(size: 6, color: t.primary, pulsing: true),
              const SizedBox(width: 4),
              Text(
                '生成中',
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: t.primary),
              ),
            ],
          ),
        );
      }
      if (s.unread || widget.extraUnread) {
        return Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(color: t.primary, shape: BoxShape.circle),
        );
      }
      return null;
    }

    final statusBadge = buildStatusBadge();

    final rowAnimDur = GrassBagMotion.duration(context, const Duration(milliseconds: 180));
    final rowContent = Row(
      children: [
        AnimatedSize(
          duration: rowAnimDur,
          curve: Curves.easeOutCubic,
          alignment: Alignment.centerLeft,
          child: widget.multiSelectMode
              ? Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: AnimatedSwitcher(
                    duration: GrassBagMotion.duration(
                      context,
                      const Duration(milliseconds: 160),
                    ),
                    switchInCurve: Curves.easeOutBack,
                    switchOutCurve: Curves.easeInCubic,
                    transitionBuilder: (child, anim) => FadeTransition(
                      opacity: anim,
                      child: ScaleTransition(
                        scale: Tween<double>(begin: 0.72, end: 1.0).animate(anim),
                        child: child,
                      ),
                    ),
                    child: Icon(
                      widget.selected
                          ? CupertinoIcons.checkmark_circle_fill
                          : CupertinoIcons.circle,
                      key: ValueKey(widget.selected),
                      size: 18,
                      color: widget.selected ? t.primary : t.text3,
                    ),
                  ),
                )
              : const SizedBox.shrink(),
        ),
        // Slim left theme accent bar aligned with approved U2 Settings & Command Palette PR #71
        if (highlighted && !widget.multiSelectMode) ...[
          Container(
            width: 3.0,
            height: 18.0,
            decoration: BoxDecoration(
              color: t.primary,
              borderRadius: BorderRadius.circular(2.0),
            ),
          ),
          const SizedBox(width: 7.5),
        ],
        if (s.pinned) ...[
          Icon(CupertinoIcons.pin_fill, size: 11.5, color: t.primary),
          const SizedBox(width: 5),
        ],
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text.rich(
                      TextSpan(
                        children: _highlightQuerySpans(
                          s.title,
                          widget.searchQuery,
                          TextStyle(
                            fontSize: 13.5,
                            fontWeight: widget.active ? FontWeight.w600 : FontWeight.w400,
                            color: (widget.active || _hovered) ? t.text : t.text2,
                          ),
                          t.primary,
                        ),
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (widget.branchBadgeLabel != null) ...[
                    const SizedBox(width: 5),
                    GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: widget.onTapBranchBadge,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 5),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                          decoration: BoxDecoration(
                            color: t.primarySoft,
                            borderRadius: BorderRadius.circular(999),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(CupertinoIcons.arrow_branch, size: 9.5, color: t.primary),
                              const SizedBox(width: 2.5),
                              Text(
                                widget.branchBadgeLabel!,
                                style: TextStyle(
                                  fontSize: 9.8,
                                  fontWeight: FontWeight.w600,
                                  color: t.primary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              if (showSnippet) ...[
                const SizedBox(height: 2),
                Text.rich(
                  TextSpan(
                    children: _highlightQuerySpans(
                      cleanSnippet,
                      widget.searchQuery,
                      TextStyle(fontSize: 11, color: t.text3),
                      t.primary,
                    ),
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ] else if (showMetaLine) ...[
                const SizedBox(height: 1.5),
                Row(
                  children: [
                    if (wsLabel.isNotEmpty) ...[
                      Flexible(
                        child: Text(
                          wsLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w500,
                            color: t.text3,
                          ),
                        ),
                      ),
                      if (relTime.isNotEmpty)
                        Text(
                          ' · ',
                          style: TextStyle(
                            fontSize: 10.5,
                            color: t.text3.withValues(alpha: 0.78),
                          ),
                        ),
                    ],
                    if (relTime.isNotEmpty)
                      Text(
                        relTime,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontFeatures: const [FontFeature.tabularFigures()],
                          color: t.text3.withValues(alpha: 0.92),
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ),
        ),
        if (statusBadge != null) ...[
          const SizedBox(width: 6),
          statusBadge,
        ],
        AnimatedSize(
          duration: rowAnimDur,
          curve: Curves.easeOutCubic,
          alignment: Alignment.centerRight,
          child: !widget.multiSelectMode
              ? Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const SizedBox(width: 2),
                    AnimatedSize(
                      duration: GrassBagMotion.duration(
                        context,
                        const Duration(milliseconds: 140),
                        reduced: const Duration(milliseconds: 1),
                      ),
                      curve: Curves.easeOutCubic,
                      child: _hovered
                          ? Tooltip(
                              message: s.pinned ? '取消置顶' : '置顶对话',
                              child: GrassBagSpringTap(
                                onTap: widget.onTogglePin,
                                pressedScale: 0.88,
                                borderRadius: 999,
                                haptic: true,
                                child: SizedBox(
                                  width: 32,
                                  height: 34,
                                  child: Center(
                                    child: Icon(
                                      s.pinned ? CupertinoIcons.pin_slash : CupertinoIcons.pin,
                                      size: 13.5,
                                      color: t.text3,
                                    ),
                                  ),
                                ),
                              ),
                            )
                          : const SizedBox.shrink(),
                    ),
                    Builder(
                      builder: (btnCtx) => Tooltip(
                        message: '更多操作',
                        excludeFromSemantics: true,
                        child: Semantics(
                          button: true,
                          label: '更多操作',
                          child: MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () {
                                if (_swipeSpring.value.abs() > 4.0) {
                                  _closeSwipe();
                                  return;
                                }
                                HapticFeedback.selectionClick();
                                final box = btnCtx.findRenderObject() as RenderBox?;
                                final rect = (box != null && box.hasSize && box.attached)
                                    ? (box.localToGlobal(Offset.zero) & box.size)
                                    : null;
                                widget.onMoreActions(rect?.center, rect);
                              },
                              child: SizedBox(
                                width: 40,
                                height: 38,
                                child: Center(
                                  child: Icon(
                                    CupertinoIcons.ellipsis,
                                    size: 15.5,
                                    color: (widget.active || _hovered)
                                        ? t.text2
                                        : t.text3.withValues(alpha: 0.76),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                )
              : const SizedBox.shrink(),
        ),
      ],
    );

    final hasScrubMenu = widget.longPressMenuBuilder != null;
    final rowCardRadius = widget.isTabletDocked
        ? GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius
        : 14.0;
    final rowClipRadius = widget.isTabletDocked
        ? GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius
        : 18.0;
    final actionCapsuleRadius = widget.isTabletDocked
        ? GrassBagPageTransitionsBuilder.concentricRadius(
            rowClipRadius,
            _kSwipeActionVerticalInset,
          )
        : 15.0;
    final rowCard = GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTapDown: (_) => _schedulePress(),
      onTapUp: (_) => _clearPress(),
      onTapCancel: _clearPress,
      onTap: () {
        if (_swipeSpring.value.abs() > 4.0) {
          _closeSwipe();
          return;
        }
        _flashOnQuickTap();
        widget.onTap();
      },
      onLongPressStart: (widget.multiSelectMode || hasScrubMenu)
          ? null
          : (d) {
              if (_draggingSwipe || _swipeSpring.value.abs() > 4.0) return;
              _clearPress();
              GrassBagHaptics.boundary();
              final box = context.findRenderObject() as RenderBox?;
              final rect = (box != null && box.hasSize && box.attached)
                  ? (box.localToGlobal(Offset.zero) & box.size)
                  : null;
              widget.onMoreActions(d.globalPosition, rect);
            },
      onSecondaryTapDown: (widget.multiSelectMode || hasScrubMenu)
          ? null
          : (d) {
              if (_draggingSwipe || _swipeSpring.value.abs() > 4.0) return;
              final box = context.findRenderObject() as RenderBox?;
              final rect = (box != null && box.hasSize && box.attached)
                  ? (box.localToGlobal(Offset.zero) & box.size)
                  : null;
              widget.onMoreActions(d.globalPosition, rect);
            },
      child: Builder(
        builder: (rowCtx) {
          final menuActive = isGrassBagLongPressActive(rowCtx);
          return ValueListenableBuilder<bool>(
            valueListenable: _pressed,
            child: rowContent,
            builder: (_, pressed, child) {
              final showActiveFill = pressed || menuActive;
              return AnimatedScale(
                scale: pressed && !menuActive && !GrassBagMotion.reduceMotion(rowCtx)
                    ? 0.985
                    : 1.0,
                duration: GrassBagMotion.duration(rowCtx, const Duration(milliseconds: 110)),
                curve: Curves.easeOutCubic,
                child: AnimatedContainer(
                  duration: GrassBagMotion.duration(rowCtx, const Duration(milliseconds: 120)),
                  curve: Curves.easeOutCubic,
                  constraints: BoxConstraints(
                    minHeight: (showSnippet || showMetaLine) ? 56 : 46,
                  ),
                  padding: EdgeInsets.fromLTRB(
                    highlighted && !widget.multiSelectMode ? 9 : 12,
                    (showSnippet || showMetaLine) ? 8.5 : 4.5,
                    10,
                    (showSnippet || showMetaLine) ? 8.5 : 4.5,
                  ),
                  decoration: ShapeDecoration(
                    color: highlighted
                        ? t.primary.withValues(alpha: t.isDark ? 0.18 : 0.10)
                        : (showActiveFill
                            ? t.fill2
                            : (_hovered ? t.fill1 : t.fill1.withValues(alpha: 0.0))),
                    shape: RoundedSuperellipseBorder(
                      borderRadius: BorderRadius.circular(rowCardRadius),
                      side: BorderSide(
                        color: highlighted
                            ? t.primary.withValues(alpha: t.isDark ? 0.28 : 0.18)
                            : Colors.transparent,
                        width: 0.5,
                      ),
                    ),
                  ),
                  child: child,
                ),
              );
            },
          );
        },
      ),
    );

    // CRITICAL: Keep `GrassBagGlassLongPressTrigger` PERMANENTLY mounted with a constant tree
    // structure regardless of `_swipeSpring.value` — NEVER unmount it mid-drag!
    final Widget interactiveCard = hasScrubMenu
        ? GrassBagGlassLongPressTrigger(
            tier: widget.glassTier,
            enabled: !widget.multiSelectMode,
            anticipationBorderRadius: rowClipRadius,
            onWillOpen: _clearPress,
            liftedBuilder: (_) => IgnorePointer(child: rowCard),
            menuBuilder: (ctx) {
              if (_draggingSwipe || _swipeSpring.value.abs() > 3.0) return null;
              return widget.longPressMenuBuilder!(ctx);
            },
            child: rowCard,
          )
        : rowCard;

    final canSwipe = !widget.multiSelectMode;
    final swipeBackingColor = Color.lerp(t.cardSolid, Colors.black, t.isDark ? 0.12 : 0.0)!;
    final archivePillColor = t.isDark
        ? Color.lerp(t.cardSolid, Colors.white, 0.16)!
        : t.text2;

    Widget buildActionCapsuleContent({
      required IconData icon,
      required String label,
      required Color fg,
      required double availableWidth,
      double iconScale = 1.0,
    }) {
      final opacity = ((availableWidth - 20.0) / 22.0).clamp(0.0, 1.0);
      if (opacity <= 0.01) return const SizedBox.shrink();
      return ClipRect(
        child: Opacity(
          opacity: opacity,
          child: OverflowBox(
            minWidth: 0,
            maxWidth: 96,
            alignment: Alignment.center,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Transform.scale(
                  scale: iconScale,
                  child: Icon(icon, size: 15, color: fg),
                ),
                if (availableWidth >= 42.0) ...[
                  const SizedBox(height: 2),
                  Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.fade,
                    softWrap: false,
                    style: TextStyle(
                      fontSize: 10.8,
                      fontWeight: FontWeight.w600,
                      color: fg,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    }

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragStart: canSwipe ? _handleHorizontalDragStart : null,
      onHorizontalDragUpdate: canSwipe ? _handleHorizontalDragUpdate : null,
      onHorizontalDragEnd: canSwipe ? _handleHorizontalDragEnd : null,
      onHorizontalDragCancel: canSwipe ? _handleHorizontalDragCancel : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 2.5),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: ClipRSuperellipse(
            borderRadius: BorderRadius.circular(rowClipRadius),
            child: ListenableBuilder(
              listenable: _swipeSpring,
              child: interactiveCard,
              builder: (context, cardChild) {
                final dx = canSwipe ? _swipeSpring.value : 0.0;
                final absDx = dx.abs();
                final swiping = absDx > 0.5;
                final pinArmed = dx >= _kRightPinThreshold;
                final hasArchive = widget.onToggleArchive != null;
                final hasDelete = widget.onRequestDelete != null;
                final fullDeleteNow =
                    hasDelete && dx <= -(_fullSwipeDeleteThreshold - 4.0);
                final rightPinW = dx > 1.0 ? math.max(0.0, dx - 4.0) : 0.0;
                final leftRevealedW = dx < -1.0 ? math.max(0.0, -dx - 4.0) : 0.0;
                final bothLeftActions = hasArchive && hasDelete;
                final archiveW = !hasArchive
                    ? 0.0
                    : (fullDeleteNow
                        ? 0.0
                        : (bothLeftActions
                            ? math.max(0.0, (leftRevealedW - 4.0) * 0.5)
                            : leftRevealedW));
                final deleteW = !hasDelete
                    ? 0.0
                    : (fullDeleteNow
                        ? leftRevealedW
                        : (bothLeftActions
                            ? math.max(0.0, (leftRevealedW - 4.0) * 0.5)
                            : leftRevealedW));

                return Stack(
                  alignment: Alignment.center,
                  children: [
                    if (rightPinW > 0.5)
                      Positioned(
                        top: _kSwipeActionVerticalInset,
                        bottom: _kSwipeActionVerticalInset,
                        left: 0,
                        width: rightPinW,
                        child: DecoratedBox(
                          decoration: ShapeDecoration(
                            color: pinArmed
                                ? t.primary
                                : t.primary.withValues(alpha: t.isDark ? 0.22 : 0.14),
                            shape: RoundedSuperellipseBorder(
                              borderRadius: BorderRadius.circular(actionCapsuleRadius),
                            ),
                          ),
                          child: Center(
                            child: buildActionCapsuleContent(
                              icon: s.pinned
                                  ? CupertinoIcons.pin_slash_fill
                                  : CupertinoIcons.pin_fill,
                              label: s.pinned ? '取消置顶' : '置顶',
                              fg: pinArmed ? t.onPrimary : t.primary,
                              availableWidth: rightPinW,
                              iconScale: pinArmed ? 1.12 : 1.0,
                            ),
                          ),
                        ),
                      ),
                    if (leftRevealedW > 0.5 && (hasArchive || hasDelete))
                      Positioned(
                        top: _kSwipeActionVerticalInset,
                        bottom: _kSwipeActionVerticalInset,
                        right: 0,
                        width: leftRevealedW,
                        child: Row(
                          mainAxisAlignment: MainAxisAlignment.end,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (hasArchive && archiveW > 0.5)
                              SizedBox(
                                width: archiveW,
                                child: GestureDetector(
                                  key: ValueKey('swipe-archive-${s.id}'),
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () {
                                    GrassBagHaptics.selection();
                                    _closeSwipe();
                                    widget.onToggleArchive!();
                                  },
                                  child: DecoratedBox(
                                    decoration: ShapeDecoration(
                                      color: archivePillColor,
                                      shape: RoundedSuperellipseBorder(
                                        borderRadius: BorderRadius.circular(actionCapsuleRadius),
                                      ),
                                    ),
                                    child: Center(
                                      child: buildActionCapsuleContent(
                                        icon: CupertinoIcons.archivebox_fill,
                                        label: s.archived ? '还原' : '归档',
                                        fg: Colors.white,
                                        availableWidth: archiveW,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            if (bothLeftActions && archiveW > 0.5 && deleteW > 0.5)
                              const SizedBox(width: 4),
                            if (hasDelete && deleteW > 0.5)
                              SizedBox(
                                width: deleteW,
                                child: GestureDetector(
                                  key: ValueKey('swipe-delete-${s.id}'),
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () {
                                    GrassBagHaptics.selection();
                                    _closeSwipe();
                                    widget.onRequestDelete!();
                                  },
                                  child: DecoratedBox(
                                    decoration: ShapeDecoration(
                                      color: t.err,
                                      shape: RoundedSuperellipseBorder(
                                        borderRadius: BorderRadius.circular(actionCapsuleRadius),
                                      ),
                                    ),
                                    child: Center(
                                      child: buildActionCapsuleContent(
                                        icon: CupertinoIcons.trash_fill,
                                        label: '删除',
                                        fg: Colors.white,
                                        availableWidth: deleteW,
                                        iconScale: fullDeleteNow ? 1.14 : 1.0,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    Transform.translate(
                      offset: Offset(dx, 0.0),
                      child: swiping
                          ? DecoratedBox(
                              decoration: ShapeDecoration(
                                color: swipeBackingColor.withValues(
                                  alpha: (absDx / 5.0).clamp(0.0, 1.0),
                                ),
                                shape: RoundedSuperellipseBorder(
                                  borderRadius: BorderRadius.circular(rowClipRadius),
                                ),
                                shadows: [
                                  BoxShadow(
                                    color: Colors.black.withValues(
                                      alpha: (t.isDark ? 0.14 : 0.07) *
                                          (absDx / 18.0).clamp(0.0, 1.0),
                                    ),
                                    blurRadius: 6,
                                    offset: Offset(dx < 0 ? 2 : -2, 0),
                                  ),
                                ],
                              ),
                              child: cardChild,
                            )
                          : cardChild!,
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _FooterIconButton extends StatelessWidget {
  const _FooterIconButton({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.label,
    this.showBadge = false,
    this.isTabletDocked = false,
  });

  final IconData icon;
  final String? label;
  final String tooltip;
  final VoidCallback onTap;
  final bool showBadge;
  final bool isTabletDocked;

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    final hasLabel = label != null && label!.trim().isNotEmpty;
    final useConcentricDocked = isTabletDocked && hasLabel;
    final dockedR = GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius;
    final Widget orb = GrassBagSpringTap(
      onTap: onTap,
      flexLift: true,
      isCircle: !hasLabel,
      minHitWidth: 48,
      minHitHeight: 48,
      borderRadius: useConcentricDocked ? dockedR : (hasLabel ? 999 : null),
      enablePointerGlow: true,
      haptic: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(minWidth: hasLabel ? 48 : 36),
        child: GrassBagFresnelGlassSurface(
          isPill: hasLabel && !useConcentricDocked,
          isCircle: !hasLabel,
          borderRadius: useConcentricDocked ? dockedR : 18,
          innerWell: true,
          elevated: false,
          paintTopSheen: false,
          height: 38,
          width: hasLabel ? null : 36,
          padding: EdgeInsets.symmetric(horizontal: hasLabel ? 10 : 0),
          alignment: Alignment.center,
          child: hasLabel
              ? Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(icon, size: 15.5, color: t.text2),
                    const SizedBox(width: 4.5),
                    Text(
                      label!,
                      style: TextStyle(
                        fontSize: 12.8,
                        fontWeight: FontWeight.w500,
                        color: t.text2,
                      ),
                    ),
                  ],
                )
              : Icon(icon, size: 17.5, color: t.text2),
        ),
      ),
    );
    return Tooltip(
      message: tooltip,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          orb,
          if (showBadge)
            Positioned(
              top: -1,
              right: -1,
              child: IgnorePointer(
                child: Container(
                  width: 9.5,
                  height: 9.5,
                  decoration: BoxDecoration(
                    color: t.warn,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: isTabletDocked
                          ? t.sidebarDocked
                          : (t.isDark
                              ? Color.lerp(t.cardSolid, t.bgTop, 0.45)!.withValues(alpha: 0.92)
                              : Colors.white.withValues(alpha: 0.92)),
                      width: 1.5,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

@immutable
class _SidebarGroupSection {
  const _SidebarGroupSection({
    required this.groupKey,
    required this.title,
    required this.isWorkspace,
    required this.isExplicitWorkspace,
    this.dirPath,
    required this.pendingCount,
    required this.runningCount,
    required this.unreadCount,
    required this.sessions,
  });

  final String groupKey;
  final String title;
  final bool isWorkspace;
  final bool isExplicitWorkspace;
  final String? dirPath;
  final int pendingCount;
  final int runningCount;
  final int unreadCount;
  final List<ChatSessionItem> sessions;
}

class _MutableWorkspaceGroupBucket {
  _MutableWorkspaceGroupBucket({
    required this.key,
    required this.label,
    required this.explicit,
    required this.dirPath,
  });

  final String key;
  String label;
  bool explicit;
  String? dirPath;
  bool hasPinned = false;
  int maxUpdated = 0;
  int pendingCount = 0;
  int runningCount = 0;
  int unreadCount = 0;
  final List<ChatSessionItem> sessions = <ChatSessionItem>[];
}

@immutable
class _SidebarGroupHeader {
  const _SidebarGroupHeader({
    required this.groupKey,
    required this.title,
    required this.count,
    required this.isWorkspace,
    required this.isExplicitWorkspace,
    this.dirPath,
    required this.collapsed,
    this.pendingCount = 0,
    this.runningCount = 0,
    this.unreadCount = 0,
  });

  final String groupKey;
  final String title;
  final int count;
  final bool isWorkspace;
  final bool isExplicitWorkspace;
  final String? dirPath;
  final bool collapsed;
  final int pendingCount;
  final int runningCount;
  final int unreadCount;
}

/// Mounts ONLY while the drawer search box has focus so `SessionsSidebar` holds
/// zero `MediaQuery.viewInsetsOf` InheritedElement subscription at rest or on Tablet.
class _FocusedSearchInsetSpacer extends StatelessWidget {
  const _FocusedSearchInsetSpacer();

  @override
  Widget build(BuildContext context) {
    final kb = MediaQuery.viewInsetsOf(context).bottom;
    return SizedBox(height: kb > 0 ? kb : 0);
  }
}

class _FocusedSearchInsetPadding extends StatelessWidget {
  const _FocusedSearchInsetPadding({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final kb = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: kb > 0 ? kb : 0),
      child: child,
    );
  }
}

/// Drawer copy deliberately omits raw runtime and host errors. Keep those in
/// diagnostics; a phone without the runtime is not a failed LAN connection.
class _LocalDrawerStatus extends ConsumerWidget {
  const _LocalDrawerStatus({
    required this.step,
    required this.tier,
    required this.docked,
    this.cached = false,
  });

  final AndroidRuntimeStep step;
  final GrassBagGlassTier tier;
  final bool docked;
  final bool cached;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = GrassBagTokens.of(context);
    final (estimate, pct, msg, core, kernelShortName) = ref.watch(appProvider.select((s) => (
      s.nativeRuntimeStatus.runtimeDownloadSummary, s.runtimeProgressPct,
      s.runtimeProgressMsg, s.nativeRuntimeStatus.bootstrapCoreLabel,
      s.kernel.descriptor.effectiveShortName,
    )));
    final progress = pct > 0 && pct < 100 ? ' $pct%' : '…';
    final (title, detail) = switch (step) {
      AndroidRuntimeStep.checking => ('等待本机环境信息', ''),
      AndroidRuntimeStep.pausable => ('正在下载本机环境$progress', '暂停后可以继续下载'),
      AndroidRuntimeStep.deploying => ('正在部署本机环境$progress', ''),
      AndroidRuntimeStep.upgrading || AndroidRuntimeStep.switchingCore => ('正在更新本机 $kernelShortName', msg),
      AndroidRuntimeStep.download => ('尚未部署本机环境', '$estimate · 部署后可运行 $core'),
      AndroidRuntimeStep.resume => ('本机环境下载已暂停', '$estimate · 已下载的部分会保留'),
      AndroidRuntimeStep.verifyCache => ('本机环境已缓存', '校验失败可能重新下载'),
      AndroidRuntimeStep.unpack => ('尚未部署本机环境', '安装包已内置 $core，无需下载'),
      AndroidRuntimeStep.starting => ('正在启动本机引擎…', '启动后会自动同步对话'),
      AndroidRuntimeStep.start => ('本机引擎未启动', '本机环境已就绪，无需下载'),
      AndroidRuntimeStep.retry => ('本机引擎启动失败', '重试不会重新下载运行环境'),
      AndroidRuntimeStep.connecting => ('正在连接本机引擎…', ''),
      AndroidRuntimeStep.reconnect => ('本机引擎连接中断', '引擎仍在运行，重新连接即可同步对话'),
    };
    final busy = step.action == null;
    // The adjacent chat already offers setup/restart on a docked tablet.
    final showAction = !busy && !docked;
    final compact = MediaQuery.textScalerOf(context).scale(15) > 19 ||
        MediaQuery.sizeOf(context).height < 545;
    final action = AndroidRuntimeAction(step: step, tier: tier);
    final hint = TextStyle(fontSize: 12, height: 1.45, color: t.text2);
    if (cached) {
      final message = Text('$title\n显示缓存对话', style: hint);
      return TextFieldTapRegion(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 2, 18, 10),
          child: compact
              ? Wrap(runSpacing: 4, children: [message, if (showAction) action])
              : Row(children: [
                  Expanded(child: message),
                  if (showAction) ...[const SizedBox(width: 10), action],
                ]),
        ),
      );
    }
    return TextFieldTapRegion(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!compact || busy) ...[
            // Before the first native status there's no confirmed operation
            // to animate. Do not keep a ticker alive on an idle tablet.
            if (busy && step != AndroidRuntimeStep.checking)
              GrassBagActivityIndicator(radius: 10, color: t.primary)
            else
              Icon(CupertinoIcons.cube_box, size: 27, color: t.text2),
            const SizedBox(height: 12),
          ],
          Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 15,
              fontWeight: FontWeight.w600,
              color: t.text,
            ),
          ),
          if (detail.isNotEmpty && !compact) ...[
            const SizedBox(height: 5),
            Text(detail, textAlign: TextAlign.center, style: hint),
          ],
          if (showAction) ...[const SizedBox(height: 16), action],
        ],
      ),
    );
  }
}
