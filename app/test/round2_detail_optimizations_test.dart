import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/latex_math_view.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/common/preview_highlight_utils.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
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

  group('Round-2 Microscope Detail Optimizations & Bug Fixes', () {
    test('stripMarkdownForTtsForTest cleans LaTeX, tables, alerts, tilde fences, and URLs while preserving currency', () {
      const sample = '''
> [!WARNING]
> 请注意预算范围在 \$100 到 \$250 之间！

当满足 \\(x_1 + x_2 = 1\\) 且 \$a_i^2 + b_i^2\$ 时：
\\[
\\int_0^1 x^2 dx = \\frac{1}{3}
\\]
\\begin{align*}
f(x) &= x + 1
\\end{align*}

| 指标 | 数值 |
| :--- | ---: |
| 延迟 | 12ms |

- [x] 已完成优化[^1]
详情见 https://example.com/docs/perf?foo=1&bar=2

~~~python
print("should be omitted")
~~~

[^1]: 基准测试环境为 macOS。
''';
      final cleaned = GrassBagController.stripMarkdownForTtsForTest(sample);

      expect(cleaned, contains('\$100'));
      expect(cleaned, contains('\$250'));
      expect(cleaned, isNot(contains('[!WARNING]')));
      expect(cleaned, isNot(contains(r'\int_0^1')));
      expect(cleaned, isNot(contains(r'\begin{align*}')));
      expect(cleaned, isNot(contains('x_1 + x_2')));
      expect(cleaned, isNot(contains('a_i^2')));
      expect(cleaned, isNot(contains(':---')));
      expect(cleaned, isNot(contains('|')));
      expect(cleaned, contains('延迟，12ms'));
      expect(cleaned, isNot(contains('[x]')));
      expect(cleaned, isNot(contains('[^1]')));
      expect(cleaned, isNot(contains('https://example.com')));
      expect(cleaned, isNot(contains('should be omitted')));
    });

    test('parseFilePathAnchor and splitFenceInfoAndFilePath handle :L10-L25, :line:col, #L10, and fence file headers', () {
      final a1 = parseFilePathAnchor('app/lib/ui/chat/turn_process_widget.dart:L120-L145');
      expect(a1.path, 'app/lib/ui/chat/turn_process_widget.dart');
      expect(a1.startLine, 120);
      expect(a1.endLine, 145);

      final a2 = parseFilePathAnchor('packages/dsh/src/index.ts:42:17');
      expect(a2.path, 'packages/dsh/src/index.ts');
      expect(a2.startLine, 42);
      expect(a2.endLine, 42);

      final a3 = parseFilePathAnchor('lib/main.dart#L8-L19');
      expect(a3.path, 'lib/main.dart');
      expect(a3.startLine, 8);
      expect(a3.endLine, 19);

      final f1 = splitFenceInfoAndFilePath('dart:app/lib/state/app_state.dart');
      expect(f1.lang, 'dart');
      expect(f1.filePath, 'app/lib/state/app_state.dart');

      final f2 = splitFenceInfoAndFilePath('typescript title="src/server/router.ts"');
      expect(f2.lang, 'typescript');
      expect(f2.filePath, 'src/server/router.ts');

      final f3 = splitFenceInfoAndFilePath(
        'dart',
        '// filepath: app/lib/ui/chat/latex_math_view.dart\nclass Foo {}',
      );
      expect(f3.lang, 'dart');
      expect(f3.filePath, 'app/lib/ui/chat/latex_math_view.dart');
    });

    testWidgets('GrassBagLatexMath renders \\limits, \\cancel, \\substack, \\overbrace, \\middle, \\textcolor and preserves SelectionArea copy text', (tester) async {
      expect(GrassBagLatexMath.prefersBaselineAlignment('x_1 + y^2 = z'), isTrue);
      expect(GrassBagLatexMath.prefersBaselineAlignment(r'\frac{a}{b}'), isFalse);

      SelectedContent? capturedSelection;
      final container = ProviderContainer();
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _wrapTestApp(
          SelectionArea(
            onSelectionChanged: (content) => capturedSelection = content,
            child: const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(text: '能量公式 '),
                      WidgetSpan(
                        alignment: PlaceholderAlignment.baseline,
                        baseline: TextBaseline.alphabetic,
                        child: GrassBagLatexMath(
                          latex: 'E = mc^2',
                          selectableCopyText: r'\(E = mc^2\)',
                        ),
                      ),
                      TextSpan(text: ' 成立'),
                    ],
                  ),
                ),
                GrassBagLatexMath(
                  isDisplay: true,
                  latex:
                      r'\sum\limits_{i=1}^{n} \cancel{x_i} + \underbrace{a + b + c}_{\substack{k \ge 1 \\ k \in \mathbb{N}}} + \left\{ x \;\middle|\; \textcolor{blue}{x > 0} \right\} \overset{\text{def}}{=} 100\%',
                ),
              ],
            ),
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(GrassBagLatexMath), findsNWidgets(2));
      expect(find.textContaining('def'), findsWidgets);

      // Select all inside SelectionArea and verify the inline formula is preserved in copied text!
      final selectableState = tester.state<SelectableRegionState>(find.byType(SelectableRegion));
      selectableState.selectAll(SelectionChangedCause.keyboard);
      await tester.pump();

      expect(capturedSelection, isNotNull);
      expect(capturedSelection!.plainText, contains('能量公式'));
      expect(capturedSelection!.plainText, contains(r'\(E = mc^2\)'));
      expect(capturedSelection!.plainText, contains('成立'));
    });

    testWidgets('TurnView renders \\(...\\), bare \\begin{align*}, footnotes [^1], promoted ActionCardStep, and hides collapse-code on >40-line Mermaid preview', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      final mermaidLines = <String>[
        '```mermaid',
        'flowchart TD',
        for (var i = 0; i < 42; i++) '  N$i["节点 $i"] --> N${i + 1}["节点 ${i + 1}"]',
        '```',
      ].join('\n');

      final turn = NormalizedTurn(
        turnId: 'turn-r2',
        stableKey: 'turn-r2',
        status: 'completed',
        userMessage: const NormalizedUserMessage(
          id: 'u-r2',
          text: '检查 `inlineCode` 与 @app/lib/main.dart:L12 引用',
        ),
        steps: const [
          ToolStep(
            callId: 'c-1',
            name: 'read_file',
            title: '读取配置',
            status: 'completed',
            summary: 'ok',
          ),
          ActionCardStep(
            id: 'ac-1',
            sdui: {
              'type': 'card',
              'title': '部署确认卡片',
              'children': [
                {'type': 'text', 'text': '请确认生产环境发布参数'},
              ],
            },
          ),
        ],
        assistantText: '''
行内公式 \\(a^2 + b^2 = c^2\\) 已就绪[^1]。

\\begin{align*}
y &= mx + b \\\\
z &= x^2
\\end{align*}

$mermaidLines

[^1]: 参见勾股定理推导章节。
''',
      );

      ctrl.state = container.read(appProvider).copyWith(
            autoFoldSteps: true,
            activeSessionId: 's-r2',
            turns: [turn],
          );

      await tester.pumpWidget(
        _wrapTestApp(
          SingleChildScrollView(
            child: TurnView(
              turn: turn,
              turnIndex: 0,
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

      // 1. Both \(...\) and bare \begin{align*}...\end{align*} render via 2D GrassBagLatexMath!
      expect(find.byType(GrassBagLatexMath), findsNWidgets(2));
      expect(find.textContaining(r'\begin{align*}'), findsNothing);

      // 2. Footnote definition renders cleanly.
      expect(find.textContaining('参见勾股定理推导章节'), findsOneWidget);

      // 3. ActionCardStep stays promoted and visible even when autoFoldSteps folded ToolStep!
      expect(find.textContaining('部署确认卡片'), findsOneWidget);

      // 4. >40-line Mermaid block in preview mode does NOT falsely show "收起代码"!
      expect(find.text('收起代码'), findsNothing);
    });

    test('Composer slash argument hints, @ mention :L10-L25 line-anchor splitting, acronym scoring, and command prefix revocation work cleanly', () {
      // 1. Slash command ghost argument hints
      expect(ChatComposerDock.slashCommandArgumentHintFor('/compact '), isNotNull);
      expect(ChatComposerDock.slashCommandArgumentHintFor('/goal '), isNotNull);
      expect(ChatComposerDock.slashCommandArgumentHintFor('/model '), isNotNull);
      expect(ChatComposerDock.slashCommandArgumentHintFor('/skill:audit '), isNotNull);
      expect(ChatComposerDock.slashCommandArgumentHintFor('/compact'), isNull);
      expect(ChatComposerDock.slashCommandArgumentHintFor('/compact keep auth'), isNull);

      // 2. @ mention query + line-range anchor splitting
      final m1 = ChatComposerDock.splitMentionQueryAndLineAnchor('composer_bar.dart:L10-L25');
      expect(m1.query, 'composer_bar.dart');
      expect(m1.lineSuffix, ':L10-L25');

      final m2 = ChatComposerDock.splitMentionQueryAndLineAnchor('turn_process:42');
      expect(m2.query, 'turn_process');
      expect(m2.lineSuffix, ':L42');

      final m3 = ChatComposerDock.splitMentionQueryAndLineAnchor('session:abc-123');
      expect(m3.query, 'session:abc-123');
      expect(m3.lineSuffix, isEmpty);

      // 3. Word-boundary acronym scoring (@tpw -> turn_process_widget.dart)
      final acronymRank = ChatComposerDock.scoreMentionCandidate(
        'tpw:L10-L20',
        'app/lib/ui/chat/turn_process_widget.dart',
        '',
      );
      final subsequenceNoiseRank = ChatComposerDock.scoreMentionCandidate(
        'tpw',
        'app/lib/utils/text_parse_helper_wrapper.dart',
        '',
      );
      expect(acronymRank, 2);
      expect(acronymRank, lessThanOrEqualTo(subsequenceNoiseRank));

      // 4. Session command-prefix revocation & session-delete cleanup
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      ctrl.state = container.read(appProvider).copyWith(
            activeSessionId: 'sess-cmd',
            sessions: const [
              ChatSessionItem(id: 'sess-cmd', title: '命令测试', group: '今天'),
            ],
            sessionAllowedCommandPrefixes: const {'git status', 'flutter test'},
          );

      ctrl.revokeAllowedCommandPrefix('git status');
      expect(container.read(appProvider).sessionAllowedCommandPrefixes, {'flutter test'});

      ctrl.clearAllowedCommandPrefixesForActiveSession();
      expect(container.read(appProvider).sessionAllowedCommandPrefixes, isEmpty);
    });

    testWidgets('SessionsSidebar groups Turn-0 sibling branches, aggregates sibling status, and expands immediately on badge tap', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      ctrl.state = container.read(appProvider).copyWith(
            activeSessionId: 'root-sess',
            sessions: const [
              ChatSessionItem(
                id: 'root-sess',
                title: '首轮方案 A',
                group: '今天',
                updatedAt: 2000,
              ),
              ChatSessionItem(
                id: 'turn0-fork',
                title: '首轮方案 B',
                group: '今天',
                running: true,
                updatedAt: 1900,
              ),
            ],
            sessionBranches: const {
              'root-sess': SessionBranchNode(
                sessionId: 'root-sess',
                rootSessionId: 'root-sess',
                branchTurnIndex: 0,
                createdAtMs: 1000,
              ),
              'turn0-fork': SessionBranchNode(
                sessionId: 'turn0-fork',
                rootSessionId: 'root-sess',
                parentSessionId: null, // Turn-0 branch has null parentSessionId!
                branchTurnIndex: 0,
                createdAtMs: 1500,
              ),
            },
          );

      await tester.pumpWidget(
        _wrapTestApp(
          SizedBox(
            width: 320,
            height: 640,
            child: SessionsSidebar(
              isTabletDocked: true,
              onOpenTerminal: () {},
              onOpenFeatures: () {},
              onOpenSettings: () {},
              onOpenHostsSettings: () {},
            ),
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      // Turn-0 sibling is grouped under "2 分支", and hidden sibling's `running` status is surfaced!
      expect(find.text('2 分支'), findsOneWidget);
      expect(find.text('首轮方案 A'), findsOneWidget);
      expect(find.text('首轮方案 B'), findsNothing);
      expect(find.text('生成中'), findsOneWidget);

      // Tapping "2 分支" must invalidate _ensureFlatItems cache immediately and reveal both branches!
      await tester.tap(find.text('2 分支'));
      await tester.pumpAndSettle();

      expect(find.text('收起分支'), findsWidgets);
      expect(find.text('首轮方案 A'), findsOneWidget);
      expect(find.text('首轮方案 B'), findsOneWidget);
      expect(find.textContaining('首轮分支'), findsOneWidget);
    });
  });
}
