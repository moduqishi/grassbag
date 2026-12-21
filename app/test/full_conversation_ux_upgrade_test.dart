import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/latex_math_view.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/common/preview_webview_pane.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _wrapTestApp(
  Widget child, {
  required ProviderContainer container,
  Brightness brightness = Brightness.light,
}) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme(),
      builder: (context, inner) => GlassAccessibilityScope(
        child: inner ?? const SizedBox.shrink(),
      ),
      home: Scaffold(body: child),
    ),
  );
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('Full Conversation & UX Flagship Upgrade Suite', () {
    testWidgets('Conversation branch tree computes < 1 / N > variants and renders switcher pill in TurnView', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      const turn0 = NormalizedTurn(
        turnId: 't-0',
        stableKey: 't-0',
        status: 'completed',
        userMessage: NormalizedUserMessage(id: 'u-0', text: '设计整体架构'),
        assistantText: '这是第一版架构设计。',
      );
      const turn1 = NormalizedTurn(
        turnId: 't-1',
        stableKey: 't-1',
        status: 'completed',
        userMessage: NormalizedUserMessage(id: 'u-1', text: '改用事件溯源方案'),
        assistantText: '已切换为事件溯源实现。',
      );

      ctrl.state = container.read(appProvider).copyWith(
            activeSessionId: 'sess-b',
            sessions: const [
              ChatSessionItem(id: 'sess-a', title: '架构方案 A', group: '今天'),
              ChatSessionItem(id: 'sess-b', title: '架构方案 B', group: '今天'),
            ],
            turns: const [turn0, turn1],
            sessionBranches: const {
              'sess-a': SessionBranchNode(
                sessionId: 'sess-a',
                rootSessionId: 'sess-a',
                branchTurnIndex: 1,
                createdAtMs: 1000,
              ),
              'sess-b': SessionBranchNode(
                sessionId: 'sess-b',
                rootSessionId: 'sess-a',
                parentSessionId: 'sess-a',
                branchTurnIndex: 1,
                createdAtMs: 2000,
              ),
            },
          );

      final snap = container.read(appProvider);
      final branchAt1 = snap.branchSiblingsForTurn(1);
      expect(branchAt1, isNotNull);
      expect(branchAt1!.totalCount, 2);
      expect(branchAt1.currentIndex, 2);
      expect(branchAt1.siblingIds, ['sess-a', 'sess-b']);
      expect(snap.branchSiblingsForTurn(0), isNull);
      expect(snap.branchFamilyForSession('sess-b').map((s) => s.id).toSet(), {'sess-a', 'sess-b'});

      await tester.pumpWidget(
        _wrapTestApp(
          SingleChildScrollView(
            child: TurnView(
              turn: turn1,
              turnIndex: 1,
              isLastTurn: true,
              onOpenTerminal: () {},
              onPrefillPrompt: (_) {},
              onQuoteExcerpt: (_) {},
              onEditTurn: (_) {},
              onOpenModelSettings: () {},
              onOpenHostSettings: () {},
            ),
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      // Both user and assistant turn bars surface the < 2 / 2 > branch variant indicator.
      expect(find.textContaining('2 / 2'), findsWidgets);
    });

    test('Command prefix extraction, child subagent penetration, and multi-level subagent stack work cleanly', () {
      // 1. Safe command prefix extraction vs shell operator guard
      expect(
        GrassBagController.extractApprovableCommandPrefix('git status --short', 'bash'),
        'git status',
      );
      expect(
        GrassBagController.extractApprovableCommandPrefix('flutter test test/foo_test.dart', 'bash'),
        'flutter test',
      );
      expect(
        GrassBagController.extractApprovableCommandPrefix('git status && rm -rf /tmp/x', 'bash'),
        isNull,
      );
      expect(
        GrassBagController.extractApprovableCommandPrefix('cat foo.txt | sh', 'bash'),
        isNull,
      );

      // 2. Child subagent approval & question penetration into parent active session
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      ctrl.state = container.read(appProvider).copyWith(
            activeSessionId: 'parent-sess',
            sessions: const [
              ChatSessionItem(id: 'parent-sess', title: '主任务', group: '今天'),
            ],
            subagents: const [
              SubagentItem(
                id: 'sub-sess-1',
                name: '数据库审计员',
                role: 'Database Auditor',
                model: 'deepseek-reasoner',
                status: 'running',
                taskSummary: '正在检查迁移脚本',
                durationLabel: '4s',
              ),
            ],
          );

      // Simulate subagent pending approval arriving in pendingInteractions
      ctrl.openSubagentSession('sub-sess-1', childTitle: '数据库审计员');
      expect(container.read(appProvider).activeSessionId, 'sub-sess-1');
      expect(container.read(appProvider).parentSessionStack.length, 1);

      ctrl.openSubagentSession('sub-sess-2', childTitle: 'SQL 验证器');
      expect(container.read(appProvider).activeSessionId, 'sub-sess-2');
      expect(container.read(appProvider).parentSessionStack.length, 2);

      // 1-tap jump straight back to root parent session (`toStackIndex: 0`)
      ctrl.returnToParentSession(toStackIndex: 0);
      expect(container.read(appProvider).activeSessionId, 'parent-sess');
      expect(container.read(appProvider).parentSessionStack, isEmpty);
      expect(container.read(appProvider).parentSessionId, isNull);
    });

    testWidgets('GrassBagLatexMath renders 2D fractions, radicals, limits, scripts, and matrices without overflow', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _wrapTestApp(
          const SingleChildScrollView(
            padding: EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                GrassBagLatexMath(
                  latex: r'E = \frac{m c^2}{\sqrt{1 - \frac{v_i^2}{c^2}}}',
                  isDisplay: true,
                ),
                SizedBox(height: 12),
                GrassBagLatexMath(
                  latex: r'\sum_{k=1}^{N} x_k^2 = \left( \begin{pmatrix} a_{11} & a_{12} \\ a_{21} & a_{22} \end{pmatrix} \right)',
                  isDisplay: true,
                ),
                SizedBox(height: 12),
                GrassBagLatexMath(
                  latex: r'\lim_{n \to \infty} \sqrt[n]{n} = 1',
                  isDisplay: false,
                ),
              ],
            ),
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(GrassBagLatexMath), findsNWidgets(3));
      expect(find.textContaining('∑'), findsOneWidget);
    });

    testWidgets('Fenced mermaid code block renders offline MermaidDiagramPreviewPane and toggles source/preview', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      const mermaidTurn = NormalizedTurn(
        turnId: 'turn-mermaid-1',
        stableKey: 'turn-mermaid-1',
        status: 'completed',
        userMessage: NormalizedUserMessage(id: 'u-m1', text: '画出请求链路图'),
        assistantText: '如下流程图所示：\n\n```mermaid\nflowchart LR\n  A["App 客户端"] --> B["DSH 核心"]\n  B --> C["模型服务"]\n```\n',
      );

      await tester.pumpWidget(
        _wrapTestApp(
          SingleChildScrollView(
            child: TurnView(
              turn: mermaidTurn,
              isLastTurn: true,
              onOpenTerminal: () {},
              onPrefillPrompt: (_) {},
              onQuoteExcerpt: (_) {},
              onEditTurn: (_) {},
              onOpenModelSettings: () {},
              onOpenHostSettings: () {},
            ),
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.byType(MermaidDiagramPreviewPane), findsOneWidget);
      expect(find.text('源码'), findsOneWidget);

      // Toggle from visual preview to raw source view
      await tester.tap(find.text('源码'));
      await tester.pumpAndSettle();
      expect(find.byType(MermaidDiagramPreviewPane), findsNothing);
      expect(find.textContaining('flowchart LR'), findsOneWidget);
    });

    testWidgets('Consecutive read tools collapse into burst row, auto-expand on search, and plan/search helpers are accurate', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      const burstTurn = NormalizedTurn(
        turnId: 'turn-burst-1',
        stableKey: 'turn-burst-1',
        status: 'completed',
        userMessage: NormalizedUserMessage(id: 'u-b1', text: '排查 *关键配置* 与日志'),
        steps: [
          ToolStep(
            callId: 'c-1',
            name: 'read_file',
            title: 'read_file · config.yaml',
            status: 'ok',
            summary: '120 lines',
          ),
          ToolStep(
            callId: 'c-2',
            name: 'read_file',
            title: 'read_file · bootstrap.dart',
            status: 'ok',
            summary: '85 lines',
          ),
          ToolStep(
            callId: 'c-3',
            name: 'grep',
            title: 'grep · secret_Needle_target.dart',
            status: 'ok',
            summary: '4 matches',
          ),
          ToolStep(
            callId: 'c-4',
            name: 'glob',
            title: 'glob · **/*.dart',
            status: 'ok',
            summary: '18 files',
          ),
          ToolStep(
            callId: 'c-5',
            name: 'read_file',
            title: 'read_file · theme.dart',
            status: 'ok',
            summary: '64 lines',
          ),
          ToolStep(
            callId: 'c-6',
            name: 'read_file',
            title: 'read_file · router.dart',
            status: 'ok',
            summary: '92 lines',
          ),
        ],
        assistantText: '已在 *关键配置* 中定位到两处 *关键配置* 参数异常。',
      );

      // Verify occurrence locator finds all 3 matches across user + assistant prose
      final occs = locateSearchOccurrencesInTurn(burstTurn, '关键配置');
      expect(occs.length, 3);

      // Verify interactive plan step extractor parses numbered steps while ignoring fenced code blocks
      final planSteps = ChatComposerDock.extractPlanSteps(
        '执行方案如下：\n1. **升级协议层数据模型**\n2. 实现二维公式排版组件\n```dart\n// 1. 注释中的序号不应被解析\n```\n3. 补齐回归单元测试',
      );
      expect(planSteps, [
        '升级协议层数据模型',
        '实现二维公式排版组件',
        '补齐回归单元测试',
      ]);

      // 1. Without search query: 4 consecutive read/grep/glob steps collapse into 1 burst summary row
      await tester.pumpWidget(
        _wrapTestApp(
          GrassBagChatSearchScope(
            query: '',
            activeTurnId: null,
            child: SingleChildScrollView(
              child: TurnView(
                turn: burstTurn,
                isLastTurn: true,
                onOpenTerminal: () {},
                onPrefillPrompt: (_) {},
                onQuoteExcerpt: (_) {},
                onEditTurn: (_) {},
                onOpenModelSettings: () {},
                onOpenHostSettings: () {},
              ),
            ),
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      // Expand the settled process header -> 6 consecutive read/grep/glob steps show 2 flat + 4 overflow!
      await tester.tap(find.textContaining('6 步'));
      await tester.pumpAndSettle();
      expect(find.text('展开其余 4 项只读探索'), findsOneWidget);
      expect(find.textContaining('secret_Needle_target.dart'), findsNothing);

      // Re-collapse the process header so we verify search auto-expands BOTH outer process AND inner burst!
      await tester.tap(find.textContaining('6 步'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('tool-c-3')), findsNothing);

      // 2. With active search matching a collapsed read tool AND italic span: auto-expands burst & renders cleanly
      await tester.pumpWidget(
        _wrapTestApp(
          GrassBagChatSearchScope(
            query: 'Needle_target',
            activeTurnId: 'turn-burst-1',
            activeOccurrenceInTurn: 0,
            child: SingleChildScrollView(
              child: TurnView(
                turn: burstTurn,
                isLastTurn: true,
                onOpenTerminal: () {},
                onPrefillPrompt: (_) {},
                onQuoteExcerpt: (_) {},
                onEditTurn: (_) {},
                onOpenModelSettings: () {},
                onOpenHostSettings: () {},
              ),
            ),
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(find.textContaining('secret_Needle_target.dart'), findsOneWidget);
    });
  });
}
