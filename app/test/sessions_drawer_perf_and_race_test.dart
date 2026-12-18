import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart'
    show NormalizedTurn, NormalizedUserMessage;
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/kernel/dsh/dsh_kernel_adapter.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _SpyDrawerController extends GrassBagController {
  final List<(String sessionId, WorkspaceItem workspace)> movedCalls = [];
  final List<Set<String>> deletedBatches = [];
  final List<String?> newChatWorkspaceCalls = [];
  int exitTemporaryChatCalls = 0;
  int startTemporaryChatCalls = 0;
  final List<String> selectedSessionCalls = [];

  @override
  Future<bool> moveSessionToWorkspace(
    String sessionId,
    WorkspaceItem targetWorkspace,
  ) async {
    movedCalls.add((sessionId, targetWorkspace));
    return true;
  }

  @override
  Future<void> deleteSessionsBatch(
    Set<String> ids, {
    bool silent = false,
  }) async {
    deletedBatches.add(Set<String>.of(ids));
  }

  @override
  void exitTemporaryChat({bool silent = false}) {
    exitTemporaryChatCalls++;
    super.exitTemporaryChat(silent: silent);
  }

  @override
  void startTemporaryChat({bool announce = true}) {
    startTemporaryChatCalls++;
    super.startTemporaryChat(announce: announce);
  }

  @override
  void startNewChat({String? workspace}) {
    newChatWorkspaceCalls.add(workspace);
    super.startNewChat(workspace: workspace);
  }

  @override
  void selectSession(
    String sessionId, {
    bool preserveParentStack = false,
    List<ParentSessionCrumb>? nextParentStack,
    String? nextParentId,
    String? nextParentTitle,
    String? nextChildTitle,
    String? nextChildWorktree,
    bool includeWorkbench = true,
    int? branchAnchorTurnIndex,
  }) {
    selectedSessionCalls.add(sessionId);
    super.selectSession(
      sessionId,
      preserveParentStack: preserveParentStack,
      nextParentStack: nextParentStack,
      nextParentId: nextParentId,
      nextParentTitle: nextParentTitle,
      nextChildTitle: nextChildTitle,
      nextChildWorktree: nextChildWorktree,
      includeWorkbench: includeWorkbench,
      branchAnchorTurnIndex: branchAnchorTurnIndex,
    );
  }
}

class _NovaKernelAdapter extends DshKernelAdapter {
  const _NovaKernelAdapter();

  @override
  KernelRuntimeDescriptor get descriptor => const KernelRuntimeDescriptor(
        kernelId: 'nova',
        displayName: 'Nova Agent Runtime',
        shortName: 'NovaCore',
        versionSpec: '@acme/nova-core',
        defaultCoreVersion: '2.4.0',
        configPathHint: '~/.nova/config.toml',
        installGuide: 'brew install nova',
        bridgePackageName: 'nova-bridge',
        lanTokenPathHint: '~/.nova/lan-token',
        presetPatchYamlPlaceholder: '- insert:\n    - id: nova-preset\n',
        accountDisplayName: 'NovaCloud',
        desktopAppDisplayName: 'Nova Studio',
        cliBinaryName: 'nova',
      );
}

const _hostA = ManagedHost(
  id: 'host-a',
  name: '研发主机 A',
  address: 'http://host-a.example.test:3080',
  isLocal: false,
  online: true,
  bridged: true,
  latency: '12 ms',
);

const _hostB = ManagedHost(
  id: 'host-b',
  name: '测试主机 B',
  address: 'http://host-b.example.test:3080',
  isLocal: false,
  online: true,
  bridged: true,
  latency: '28 ms',
);

const _wsA1 = WorkspaceItem(
  id: 'ws-a1',
  name: '项目 A',
  path: '/work/project-a',
  explicit: true,
);

const _wsA2 = WorkspaceItem(
  id: 'ws-a2',
  name: '工具箱 A',
  path: '/work/tools-a',
  explicit: true,
);

const _wsB1 = WorkspaceItem(
  id: 'ws-b1',
  name: '项目 B',
  path: '/work/project-b',
  explicit: true,
);

const _sampleTurn = NormalizedTurn(
  turnId: 'turn-temp-1',
  stableKey: 'turn-temp-1',
  status: 'completed',
  userMessage: NormalizedUserMessage(
    id: 'user-temp-1',
    text: '临时聊天测试内容',
  ),
  assistantText: '这是临时聊天的回复。',
);

Widget _wrapSidebar(
  ProviderContainer container, {
  VoidCallback? onCloseDrawer,
  bool isTabletDocked = true,
  double width = 320,
}) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
          .toMaterialTheme(),
      home: Scaffold(
        body: SizedBox(
          width: width,
          height: 760,
          child: SessionsSidebar(
            isTabletDocked: isTabletDocked,
            onCloseDrawer: onCloseDrawer,
            onOpenTerminal: () {},
            onOpenFeatures: () {},
            onOpenSettings: () {},
            onOpenHostsSettings: () {},
          ),
        ),
      ),
    ),
  );
}

({
  List<ChatSessionItem> sessions,
  List<WorkspaceItem> workspaces,
  Map<String, SessionBranchNode> branches,
}) _buildLargeDataset({
  int workspaceCount = 10,
  int plainSessionCount = 360,
  int branchFamilyCount = 80,
  int membersPerFamily = 3,
}) {
  final workspaces = [
    for (var w = 0; w < workspaceCount; w++)
      WorkspaceItem(
        id: 'ws-$w',
        name: '工作区 $w',
        path: '/work/repo-$w',
        explicit: true,
      ),
  ];

  final sessions = <ChatSessionItem>[];
  final branches = <String, SessionBranchNode>{};
  var ts = 1700000000000;

  // 80 branch families × 3 members = 240 branched sessions (including chained parent links
  // with empty rootSessionId and roots omitted as keys in `sessionBranches`!).
  for (var f = 0; f < branchFamilyCount; f++) {
    final ws = workspaces[f % workspaceCount];
    final rootId = 'fam-$f-m0';
    final useParentChainOnly = f.isEven;
    sessions.add(
      ChatSessionItem(
        id: rootId,
        title: '分支家族 $f · 主线',
        group: '今天',
        workspaceId: ws.id,
        workspaceName: ws.name,
        cwd: ws.path,
        updatedAt: ts--,
      ),
    );
    if (!useParentChainOnly) {
      branches[rootId] = SessionBranchNode(
        sessionId: rootId,
        rootSessionId: rootId,
        branchTurnIndex: 0,
        createdAtMs: ts,
      );
    }
    var prevId = rootId;
    for (var m = 1; m < membersPerFamily; m++) {
      final sid = 'fam-$f-m$m';
      sessions.add(
        ChatSessionItem(
          id: sid,
          title: '分支家族 $f · 变体 $m',
          group: '今天',
          workspaceId: ws.id,
          workspaceName: ws.name,
          cwd: ws.path,
          running: f == 0 && m == 2,
          updatedAt: ts--,
        ),
      );
      branches[sid] = SessionBranchNode(
        sessionId: sid,
        rootSessionId: useParentChainOnly ? '' : rootId,
        parentSessionId: prevId,
        branchTurnIndex: m,
        createdAtMs: ts,
      );
      prevId = sid;
    }
  }

  // 360 unbranched sessions -> 600 total sessions across 10 workspaces.
  for (var i = 0; i < plainSessionCount; i++) {
    final ws = workspaces[i % workspaceCount];
    sessions.add(
      ChatSessionItem(
        id: 'plain-$i',
        title: '常规对话 #$i',
        group: i < 120 ? '今天' : (i < 240 ? '昨天' : '本周'),
        workspaceId: ws.id,
        workspaceName: ws.name,
        cwd: ws.path,
        pendingApproval: i == 0,
        unread: i == 1,
        updatedAt: ts--,
      ),
    );
  }

  return (sessions: sessions, workspaces: workspaces, branches: branches);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    SessionsSidebar.debugCacheMetrics = null;
  });

  tearDown(() {
    SessionsSidebar.debugCacheMetrics = null;
    GrassBagController.disableAutoAppUpdateCheck = false;
  });

  group('SessionsSidebar O(N+B) branch grouping & activeSessionId cache stability', () {
    testWidgets(
      '600 sessions + 80 branch families: switching activeSessionId hits cache with ZERO regrouping',
      (tester) async {
        final metrics = SessionsSidebarCacheMetrics();
        SessionsSidebar.debugCacheMetrics = metrics;

        final data = _buildLargeDataset();
        expect(data.sessions.length, 600);
        expect(data.branches.length, greaterThanOrEqualTo(160));

        final ctrl = _SpyDrawerController();
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          activeHostId: _hostA.id,
          hosts: const [_hostA],
          connectionPhase: ConnectionPhase.connected,
          sessionGroupMode: SessionGroupMode.workspace,
          workspaces: data.workspaces,
          sessions: data.sessions,
          sessionBranches: data.branches,
          activeSessionId: 'plain-0',
        );

        await tester.pumpWidget(_wrapSidebar(container));
        await tester.pumpAndSettle();

        expect(metrics.scopedCounterRebuilds, 1);
        expect(metrics.baseFilterAndBranchRebuilds, 1);
        expect(metrics.branchGroupingRebuilds, 1);
        expect(metrics.flatListRebuilds, 1);

        // Family 0 uses parent-chain-only resolution (no root key in sessionBranches),
        // and member 2 is running so it is promoted as the default collapsed representative.
        expect(find.text('3 分支'), findsWidgets);
        expect(find.text('分支家族 0 · 变体 2'), findsOneWidget);
        expect(find.text('分支家族 0 · 主线'), findsNothing);

        // Switch activeSessionId 30 times across regular sessions and default branch reps:
        // MUST trigger ZERO base/branch/group/flat recomputations!
        final switchTargets = <String>[
          for (var i = 1; i <= 25; i++) 'plain-$i',
          'fam-0-m2', // default representative of collapsed family 0
          'fam-1-m0', // default representative of collapsed family 1
          'plain-100',
          'plain-250',
          'plain-359',
        ];
        for (final targetId in switchTargets) {
          ctrl.state = ctrl.state.copyWith(activeSessionId: targetId);
          await tester.pump();
        }

        expect(metrics.scopedCounterRebuilds, 1);
        expect(metrics.baseFilterAndBranchRebuilds, 1);
        expect(metrics.branchGroupingRebuilds, 1);
        expect(metrics.flatListRebuilds, 1);
      },
    );

    testWidgets(
      'collapsing/auto-expanding groups and promoting a hidden branch sibling avoid base O(N log N) recompute',
      (tester) async {
        final metrics = SessionsSidebarCacheMetrics();
        SessionsSidebar.debugCacheMetrics = metrics;

        final data = _buildLargeDataset(
          workspaceCount: 4,
          plainSessionCount: 40,
          branchFamilyCount: 10,
          membersPerFamily: 3,
        );
        final ctrl = _SpyDrawerController();
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          activeHostId: _hostA.id,
          hosts: const [_hostA],
          connectionPhase: ConnectionPhase.connected,
          sessionGroupMode: SessionGroupMode.workspace,
          workspaces: data.workspaces,
          sessions: data.sessions,
          sessionBranches: data.branches,
          activeSessionId: 'plain-1',
        );

        await tester.pumpWidget(_wrapSidebar(container));
        await tester.pumpAndSettle();

        expect(metrics.scopedCounterRebuilds, 1);
        expect(metrics.baseFilterAndBranchRebuilds, 1);
        expect(metrics.branchGroupingRebuilds, 1);
        expect(metrics.flatListRebuilds, 1);

        // 1. Collapse "工作区 0" header -> ONLY Stage 3 (flatListRebuilds) should run!
        await tester.tap(find.text('工作区 0'));
        await tester.pumpAndSettle();

        expect(metrics.scopedCounterRebuilds, 1);
        expect(metrics.baseFilterAndBranchRebuilds, 1);
        expect(metrics.branchGroupingRebuilds, 1);
        expect(metrics.flatListRebuilds, 2);
        expect(find.text('分支家族 0 · 变体 2'), findsNothing);

        // 2. Select a regular session inside the collapsed "工作区 0" ->
        // group auto-expands, STILL ZERO Stage 0 / 1 / 2 recomputations!
        ctrl.state = ctrl.state.copyWith(activeSessionId: 'plain-0');
        await tester.pumpAndSettle();

        expect(metrics.scopedCounterRebuilds, 1);
        expect(metrics.baseFilterAndBranchRebuilds, 1);
        expect(metrics.branchGroupingRebuilds, 1);
        expect(metrics.flatListRebuilds, 3);
        expect(find.text('分支家族 0 · 变体 2'), findsOneWidget);

        // 3. Switch activeSessionId to a HIDDEN non-default sibling (`fam-0-m0`):
        // Stage 0 & Stage 1 MUST stay at 1; Stage 2 & 3 promote `fam-0-m0` to visible rep!
        ctrl.state = ctrl.state.copyWith(activeSessionId: 'fam-0-m0');
        await tester.pumpAndSettle();

        expect(metrics.scopedCounterRebuilds, 1);
        expect(metrics.baseFilterAndBranchRebuilds, 1);
        expect(metrics.branchGroupingRebuilds, 2);
        expect(metrics.flatListRebuilds, 4);
        expect(find.text('分支家族 0 · 主线'), findsOneWidget);
        expect(find.text('分支家族 0 · 变体 2'), findsNothing);

        // 4. Expand the branch family by tapping its "3 分支" badge ->
        // STILL ZERO Stage 0 / Stage 1 recomputations!
        await tester.tap(find.text('3 分支').first);
        await tester.pumpAndSettle();

        expect(metrics.scopedCounterRebuilds, 1);
        expect(metrics.baseFilterAndBranchRebuilds, 1);
        expect(metrics.branchGroupingRebuilds, 3);
        expect(metrics.flatListRebuilds, 5);
        expect(find.text('分支家族 0 · 主线'), findsOneWidget);
        expect(find.text('分支家族 0 · 变体 1'), findsOneWidget);
        expect(find.text('分支家族 0 · 变体 2'), findsOneWidget);

        // 5. Clicking between expanded siblings triggers ZERO recomputations at all stages!
        ctrl.state = ctrl.state.copyWith(activeSessionId: 'fam-0-m1');
        await tester.pump();
        ctrl.state = ctrl.state.copyWith(activeSessionId: 'fam-0-m2');
        await tester.pump();

        expect(metrics.scopedCounterRebuilds, 1);
        expect(metrics.baseFilterAndBranchRebuilds, 1);
        expect(metrics.branchGroupingRebuilds, 3);
        expect(metrics.flatListRebuilds, 5);
      },
    );
  });

  group('SessionsSidebar cross-host move & temporary chat exit async races', () {
    Future<void> openMoreMenuForRow(WidgetTester tester, String sessionId) async {
      final row = find.byKey(ValueKey('row-$sessionId'));
      expect(row, findsOneWidget);
      final moreBtn = find.descendant(
        of: row,
        matching: find.byIcon(CupertinoIcons.ellipsis),
      );
      expect(moreBtn, findsOneWidget);
      await tester.tap(moreBtn);
      await tester.pumpAndSettle();
    }

    testWidgets(
      'cross-host switch while "移入工作区" sheet is open (and A->B->A switch) blocks stale move',
      (tester) async {
        final ctrl = _SpyDrawerController();
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        const sessionA = ChatSessionItem(
          id: 'sess-a1',
          title: '主机 A 的会话',
          group: '今天',
          workspaceId: 'ws-a1',
          workspaceName: '项目 A',
          cwd: '/work/project-a',
          updatedAt: 5000,
        );
        const sessionB = ChatSessionItem(
          id: 'sess-b1',
          title: '主机 B 的会话',
          group: '今天',
          workspaceId: 'ws-b1',
          workspaceName: '项目 B',
          cwd: '/work/project-b',
          updatedAt: 5000,
        );

        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          activeHostId: _hostA.id,
          hosts: const [_hostA, _hostB],
          connectionPhase: ConnectionPhase.connected,
          workspaces: const [_wsA1, _wsA2],
          sessions: const [sessionA],
          activeSessionId: sessionA.id,
        );

        await tester.pumpWidget(_wrapSidebar(container));
        await tester.pumpAndSettle();

        // Case 1: Open "移入工作区" sheet on host-a, then switch to host-b before tapping tile.
        await openMoreMenuForRow(tester, sessionA.id);
        await tester.tap(find.text('移入工作区…'));
        await tester.pump(const Duration(milliseconds: 120));
        await tester.pumpAndSettle();
        expect(find.text('移入工作区'), findsOneWidget);
        expect(find.text('工具箱 A'), findsOneWidget);

        // Background host switch to host-b while sheet is still open!
        ctrl.state = ctrl.state.copyWith(
          activeHostId: _hostB.id,
          workspaces: const [_wsB1],
          sessions: const [sessionB],
          activeSessionId: sessionB.id,
        );
        await tester.pump();

        // Tap stale host-a workspace tile -> sheet dismisses, but move MUST be rejected!
        await tester.tap(find.text('工具箱 A'));
        await tester.pumpAndSettle();

        expect(ctrl.movedCalls, isEmpty);
        expect(ctrl.state.activeHostId, _hostB.id);
        expect(ctrl.state.activeSessionId, sessionB.id);

        // Case 2: ABA host switch (host-a -> host-b -> host-a) while sheet is open.
        ctrl.state = ctrl.state.copyWith(
          activeHostId: _hostA.id,
          workspaces: const [_wsA1, _wsA2],
          sessions: const [sessionA],
          activeSessionId: sessionA.id,
        );
        await tester.pumpAndSettle();

        await openMoreMenuForRow(tester, sessionA.id);
        await tester.tap(find.text('移入工作区…'));
        await tester.pump(const Duration(milliseconds: 120));
        await tester.pumpAndSettle();
        expect(find.text('工具箱 A'), findsOneWidget);

        // Switch host-a -> host-b -> host-a (ABA)
        ctrl.state = ctrl.state.copyWith(
          activeHostId: _hostB.id,
          workspaces: const [_wsB1],
          sessions: const [sessionB],
          activeSessionId: sessionB.id,
        );
        await tester.pump();
        ctrl.state = ctrl.state.copyWith(
          activeHostId: _hostA.id,
          workspaces: const [_wsA1, _wsA2],
          sessions: const [sessionA],
          activeSessionId: sessionA.id,
        );
        await tester.pump();

        await tester.tap(find.text('工具箱 A'));
        await tester.pumpAndSettle();
        expect(ctrl.movedCalls, isEmpty);

        // Case 3: Normal same-host move still succeeds!
        await openMoreMenuForRow(tester, sessionA.id);
        await tester.tap(find.text('移入工作区…'));
        await tester.pump(const Duration(milliseconds: 120));
        await tester.pumpAndSettle();

        await tester.tap(find.text('工具箱 A'));
        await tester.pumpAndSettle();
        expect(ctrl.movedCalls.length, 1);
        expect(ctrl.movedCalls.single.$1, sessionA.id);
        expect(ctrl.movedCalls.single.$2.id, _wsA2.id);
      },
    );

    testWidgets(
      'host switch during 90ms delayed context-menu actions prevents stale sheet/delete dialog on new host',
      (tester) async {
        final ctrl = _SpyDrawerController();
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        const sessionA = ChatSessionItem(
          id: 'sess-a1',
          title: '主机 A 会话',
          group: '今天',
          workspaceId: 'ws-a1',
          workspaceName: '项目 A',
          updatedAt: 5000,
        );
        const sessionB = ChatSessionItem(
          id: 'sess-b1',
          title: '主机 B 会话',
          group: '今天',
          workspaceId: 'ws-b1',
          workspaceName: '项目 B',
          updatedAt: 5000,
        );

        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          activeHostId: _hostA.id,
          hosts: const [_hostA, _hostB],
          connectionPhase: ConnectionPhase.connected,
          workspaces: const [_wsA1, _wsA2],
          sessions: const [sessionA],
          activeSessionId: sessionA.id,
        );

        await tester.pumpWidget(_wrapSidebar(container));
        await tester.pumpAndSettle();

        // Tap "移入工作区…", switch to host-b BEFORE the 90ms timer elapses.
        await openMoreMenuForRow(tester, sessionA.id);
        await tester.tap(find.text('移入工作区…'));
        await tester.pump(const Duration(milliseconds: 20));
        ctrl.state = ctrl.state.copyWith(
          activeHostId: _hostB.id,
          workspaces: const [_wsB1],
          sessions: const [sessionB],
          activeSessionId: sessionB.id,
        );
        await tester.pump(const Duration(milliseconds: 120));
        await tester.pumpAndSettle();

        expect(find.text('移入工作区'), findsNothing);
        expect(ctrl.movedCalls, isEmpty);

        // Switch back to host-a, tap "删除对话", switch to host-b BEFORE 90ms timer elapses.
        ctrl.state = ctrl.state.copyWith(
          activeHostId: _hostA.id,
          workspaces: const [_wsA1, _wsA2],
          sessions: const [sessionA],
          activeSessionId: sessionA.id,
        );
        await tester.pumpAndSettle();

        await openMoreMenuForRow(tester, sessionA.id);
        await tester.tap(find.text('删除对话'));
        await tester.pump(const Duration(milliseconds: 20));
        ctrl.state = ctrl.state.copyWith(
          activeHostId: _hostB.id,
          workspaces: const [_wsB1],
          sessions: const [sessionB],
          activeSessionId: sessionB.id,
        );
        await tester.pump(const Duration(milliseconds: 120));
        await tester.pumpAndSettle();

        expect(find.textContaining('删除「'), findsNothing);
        expect(ctrl.deletedBatches, isEmpty);
      },
    );

    testWidgets(
      'stale temporary-chat exit confirmation never clobbers newly selected regular session or switched host',
      (tester) async {
        final ctrl = _SpyDrawerController();
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        var closeDrawerCount = 0;
        const regularSessionA = ChatSessionItem(
          id: 'reg-a1',
          title: '常规对话 A1',
          group: '今天',
          updatedAt: 5000,
        );
        const regularSessionB = ChatSessionItem(
          id: 'reg-b1',
          title: '常规对话 B1',
          group: '今天',
          updatedAt: 5000,
        );

        // Start in a non-empty temporary chat on host-a.
        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          activeHostId: _hostA.id,
          hosts: const [_hostA, _hostB],
          connectionPhase: ConnectionPhase.connected,
          sessions: const [regularSessionA],
          isTemporaryChat: true,
          activeSessionId: 'ephemeral-a1',
          turns: const [_sampleTurn],
          sessionRenderGen: 10,
        );

        await tester.pumpWidget(
          _wrapSidebar(container, onCloseDrawer: () => closeDrawerCount++),
        );
        await tester.pumpAndSettle();

        // 1. Tap temp-chat exit button -> confirmation dialog opens.
        await tester.tap(find.byKey(const ValueKey('drawer-temp-chat-btn')));
        await tester.pumpAndSettle();
        expect(find.text('退出临时聊天？'), findsOneWidget);

        // While dialog is open, user already transitioned to regular session `reg-a1`.
        ctrl.state = ctrl.state.copyWith(
          isTemporaryChat: false,
          activeSessionId: regularSessionA.id,
          turns: const [],
          sessionRenderGen: 11,
        );
        await tester.pump();

        // Confirming the stale dialog MUST be a no-op and MUST NOT close drawer or wipe `reg-a1`!
        await tester.tap(find.text('退出并清理'));
        await tester.pumpAndSettle();

        expect(ctrl.exitTemporaryChatCalls, 0);
        expect(ctrl.state.isTemporaryChat, isFalse);
        expect(ctrl.state.activeSessionId, regularSessionA.id);
        expect(closeDrawerCount, 0);

        // 2. Re-enter non-empty temp chat on host-a, tap "新对话" -> confirm dialog opens.
        ctrl.state = ctrl.state.copyWith(
          isTemporaryChat: true,
          activeSessionId: 'ephemeral-a2',
          turns: const [_sampleTurn],
          sessionRenderGen: 12,
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('drawer-new-chat-btn')));
        await tester.pumpAndSettle();
        expect(find.text('退出并新建对话？'), findsOneWidget);

        // While dialog is open, host switches to host-b (which happens to be in its own temp chat!).
        ctrl.state = ctrl.state.copyWith(
          activeHostId: _hostB.id,
          sessions: const [regularSessionB],
          isTemporaryChat: true,
          activeSessionId: 'ephemeral-b1',
          turns: const [_sampleTurn],
          sessionRenderGen: 13,
        );
        await tester.pump();

        // Confirming the stale host-a dialog MUST NOT call startNewChat or wipe host-b's temp chat!
        await tester.tap(find.text('退出并新建'));
        await tester.pumpAndSettle();

        expect(ctrl.newChatWorkspaceCalls, isEmpty);
        expect(ctrl.state.activeHostId, _hostB.id);
        expect(ctrl.state.isTemporaryChat, isTrue);
        expect(ctrl.state.activeSessionId, 'ephemeral-b1');
        expect(closeDrawerCount, 0);

        // 3. Legitimate confirmation on host-b exits cleanly and closes drawer once!
        await tester.tap(find.byKey(const ValueKey('drawer-temp-chat-btn')));
        await tester.pumpAndSettle();
        expect(find.text('退出临时聊天？'), findsOneWidget);

        await tester.tap(find.text('退出并清理'));
        await tester.pumpAndSettle();

        expect(ctrl.exitTemporaryChatCalls, 1);
        expect(ctrl.state.isTemporaryChat, isFalse);
        expect(closeDrawerCount, 1);

        // Drain cleanup confirmation timeout (6s) and any follow-up toast timer (4.6s).
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 7));
        await tester.pump(const Duration(seconds: 6));
      },
    );

    testWidgets(
      'cross-host switch during multi-select batch delete dialog blocks stale deletion on new host',
      (tester) async {
        final ctrl = _SpyDrawerController();
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        const sessionA = ChatSessionItem(
          id: 'shared-id-1',
          title: '主机 A 会话',
          group: '今天',
          updatedAt: 5000,
        );
        const sessionB = ChatSessionItem(
          id: 'shared-id-1',
          title: '主机 B 同 ID 会话',
          group: '今天',
          updatedAt: 5000,
        );

        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          activeHostId: _hostA.id,
          hosts: const [_hostA, _hostB],
          connectionPhase: ConnectionPhase.connected,
          sessions: const [sessionA],
          activeSessionId: sessionA.id,
        );

        await tester.pumpWidget(_wrapSidebar(container));
        await tester.pumpAndSettle();

        await tester.tap(find.byTooltip('批量多选'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('row-shared-id-1')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();
        expect(find.text('删除已选 1 条对话？'), findsOneWidget);

        // Switch host while batch delete confirm dialog is open (even with identical session ID!).
        ctrl.state = ctrl.state.copyWith(
          activeHostId: _hostB.id,
          sessions: const [sessionB],
          activeSessionId: sessionB.id,
        );
        await tester.pump();

        await tester.tap(find.text('删除 (1)'));
        await tester.pumpAndSettle();

        expect(ctrl.deletedBatches, isEmpty);
      },
    );
  });

  group('SessionsSidebar dynamic kernel short-name copy decoupling', () {
    testWidgets(
      'delete dialogs and runtime upgrade status use dynamic kernel shortName instead of hardcoded DSH',
      (tester) async {
        final ctrl = _SpyDrawerController();
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        const sess = ChatSessionItem(
          id: 'nova-s1',
          title: '自定义内核对话',
          group: '今天',
          updatedAt: 5000,
        );

        ctrl.state = ctrl.state.copyWith(
          glassTier: GrassBagGlassTier.solid,
          kernel: const _NovaKernelAdapter(),
          activeHostId: _hostA.id,
          hosts: const [_hostA],
          connectionPhase: ConnectionPhase.connected,
          sessions: const [sess],
          activeSessionId: sess.id,
        );

        await tester.pumpWidget(_wrapSidebar(container));
        await tester.pumpAndSettle();

        // Open single-session delete confirmation dialog.
        final moreBtn = find.descendant(
          of: find.byKey(const ValueKey('row-nova-s1')),
          matching: find.byIcon(CupertinoIcons.ellipsis),
        );
        await tester.tap(moreBtn);
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除对话'));
        await tester.pump(const Duration(milliseconds: 120));
        await tester.pumpAndSettle();

        expect(find.textContaining('当前 NovaCore 主机移除'), findsOneWidget);
        expect(find.textContaining('DSH'), findsNothing);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();

        // Open multi-select batch delete confirmation dialog.
        await tester.tap(find.byTooltip('批量多选'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('row-nova-s1')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('删除'));
        await tester.pumpAndSettle();

        expect(find.textContaining('当前 NovaCore 主机永久移除'), findsOneWidget);
        expect(find.textContaining('DSH'), findsNothing);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
      },
    );

    test('sessions_drawer.dart contains zero hardcoded user-visible DSH string literals', () {
      final source = File('lib/ui/drawer/sessions_drawer.dart').readAsStringSync();
      final userFacingDshString = RegExp(r'''['"][^'"\n]*\bDSH\b[^'"\n]*['"]''');
      expect(
        userFacingDshString.allMatches(source).map((m) => m.group(0)).toList(),
        isEmpty,
      );
    });
  });
}
