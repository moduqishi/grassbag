import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';

void main() {
  testWidgets(
    'Expanded thinking card shows bottom collapse button in both clipped and full modes and anchors scroll on bottom collapse',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 620));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final longThinkingLines = List<String>.generate(
        72,
        (i) => '第 ${i + 1} 步推理：检查对话流式状态机与长列表视口锚定逻辑，确保滚动零跳变。',
      ).join('\n');

      final turn = NormalizedTurn(
        turnId: 'turn-cot-bottom-1',
        status: 'completed',
        userMessage: const NormalizedUserMessage(id: 'u-cot-1', text: '详细分析思考收起体验'),
        steps: [
          ReasoningStep(
            id: 'reason-long-1',
            text: longThinkingLines,
            collapsedPreview: '第 1 步推理：检查对话流式状态机',
            durationMs: 4200,
          ),
        ],
        assistantText: List<String>.generate(
          28,
          (i) => '最终回复第 ${i + 1} 段：在思考卡片底部提供一键收起并自动补偿视口位置。',
        ).join('\n\n'),
      );

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.toggleTurnProcessFor(turn.stableKey, currentlyOpen: false);
      ctrl.toggleStepExpanded('reason-long-1');

      final scrollCtrl = ScrollController();
      addTearDown(scrollCtrl.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                controller: scrollCtrl,
                child: TurnView(
                  turn: turn,
                  onOpenTerminal: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. In clipped (>18 lines) preview mode, "展开完整思考" is present with zero redundant footer spam.
      final expandRestFinder = find.byKey(const ValueKey('thinking-expand-rest-reason-long-1'));
      final bottomCollapseFinder =
          find.byKey(const ValueKey('thinking-bottom-collapse-reason-long-1'));
      expect(expandRestFinder, findsOneWidget);
      expect(bottomCollapseFinder, findsNothing);

      // 2. Expand the full 72-line thinking content -> quiet "收起长思考" appears at bottom.
      await tester.ensureVisible(expandRestFinder);
      await tester.pumpAndSettle();
      await tester.tap(expandRestFinder);
      await tester.pumpAndSettle();

      expect(expandRestFinder, findsNothing);
      expect(bottomCollapseFinder, findsOneWidget);

      // 3. Scroll down to the bottom of the expanded long thinking trace so its top header
      //    is hundreds of pixels off-screen above the viewport.
      await tester.ensureVisible(bottomCollapseFinder);
      await tester.pumpAndSettle();
      final preCollapseHeaderY = tester.getTopLeft(find.textContaining('已思考 4.2s')).dy;
      expect(preCollapseHeaderY, lessThan(-120.0));

      // 4. Tap "收起长思考": folds long trace back to clipped preview AND viewport anchors cleanly!
      await tester.tap(bottomCollapseFinder);
      await tester.pumpAndSettle();

      expect(expandRestFinder, findsOneWidget);
      final postCollapseHeaderY = tester.getTopLeft(find.textContaining('已思考 4.2s')).dy;
      expect(postCollapseHeaderY, greaterThanOrEqualTo(0.0));
      expect(postCollapseHeaderY, lessThanOrEqualTo(240.0));
    },
  );

  testWidgets(
    'Bottom "收起思考与过程" collapses multi-step _TurnProcessBlock in 1 tap even when child steps are expanded',
    (tester) async {
      final turn = NormalizedTurn(
        turnId: 'turn-proc-multi',
        status: 'completed',
        userMessage: const NormalizedUserMessage(id: 'u-multi', text: '执行多步重构'),
        steps: const [
          ReasoningStep(
            id: 'r-multi-1',
            text: '先检查 `turn_process_widget.dart` 的折叠掩码计算逻辑。\n确认 `segChildExpanded` 分支行为。',
            collapsedPreview: '先检查折叠掩码计算逻辑',
            durationMs: 1800,
          ),
          ToolStep(
            callId: 'call-read-1',
            name: 'read_file',
            title: 'read_file · turn_process_widget.dart',
            status: 'ok',
            summary: '120 lines',
          ),
          ToolStep(
            callId: 'call-edit-1',
            name: 'edit_file',
            title: 'edit_file · app_state.dart',
            status: 'ok',
            summary: '+18 -2',
          ),
        ],
        assistantText: '多步重构已完成。',
      );

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      // Open process block AND expand a child thinking step.
      ctrl.toggleTurnProcessFor(turn.stableKey, currentlyOpen: false);
      ctrl.toggleStepExpanded('r-multi-1');

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: TurnView(
                  turn: turn,
                  onOpenTerminal: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('thinking-expanded-card')), findsOneWidget);
      final topHeaderFinder = find.text('已思考 1.8s · 2 步');
      expect(topHeaderFinder, findsOneWidget);
      expect(find.text('收起思考与过程'), findsNothing);

      // Single tap on the top-level header must clear expanded child step IDs and fold the whole timeline!
      await tester.tap(topHeaderFinder);
      await tester.pumpAndSettle();

      expect(container.read(appProvider).expandedStepIds.contains('r-multi-1'), isFalse);
      expect(find.byKey(const ValueKey('thinking-expanded-card')), findsNothing);
    },
  );

  testWidgets(
    '_ToolBurstGroupRow bottom collapse folds burst group cleanly even when a child tool step was expanded',
    (tester) async {
      final turn = NormalizedTurn(
        turnId: 'turn-burst-1',
        status: 'completed',
        userMessage: const NormalizedUserMessage(id: 'u-burst', text: '检索相关文件'),
        steps: const [
          ToolStep(
            callId: 'b1',
            name: 'read_file',
            title: 'read_file · a.dart',
            status: 'ok',
            summary: '30 lines',
          ),
          ToolStep(
            callId: 'b2',
            name: 'grep',
            title: 'grep · toggleStepExpanded',
            status: 'ok',
            summary: '4 matches',
          ),
          ToolStep(
            callId: 'b3',
            name: 'read_file',
            title: 'read_file · b.dart',
            status: 'ok',
            summary: '50 lines',
          ),
          ToolStep(
            callId: 'b4',
            name: 'read_file',
            title: 'read_file · c.dart',
            status: 'ok',
            summary: '40 lines',
          ),
          ToolStep(
            callId: 'b5',
            name: 'grep',
            title: 'grep · build',
            status: 'ok',
            summary: '8 matches',
          ),
          ToolStep(
            callId: 'b6',
            name: 'read_file',
            title: 'read_file · d.dart',
            status: 'ok',
            summary: '20 lines',
          ),
        ],
        assistantText: '检索完毕。',
      );

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.toggleTurnProcessFor(turn.stableKey, currentlyOpen: false);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: TurnView(
                  turn: turn,
                  onOpenTerminal: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Expand the 6-step overflow burst toggle and expand child tool step b4.
      await tester.tap(find.text('展开其余 4 项只读探索'));
      await tester.pumpAndSettle();
      ctrl.toggleStepExpanded('b4');
      await tester.pumpAndSettle();

      expect(container.read(appProvider).expandedStepIds.contains('b4'), isTrue);
      final burstToggleBtn = find.byKey(const ValueKey('burst-toggle-b1'));
      expect(burstToggleBtn, findsOneWidget);

      await tester.ensureVisible(burstToggleBtn);
      await tester.pumpAndSettle();
      await tester.tap(burstToggleBtn);
      await tester.pumpAndSettle();

      expect(container.read(appProvider).expandedStepIds.contains('b4'), isFalse);
      expect(find.byKey(const ValueKey('tool-b4')), findsNothing);
    },
  );

  testWidgets(
    'Medium code blocks (>=20 lines) expose bottom copy bar and long replies expose "回到本轮开头" scroll action',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 600));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final codeLines = List<String>.generate(26, (i) => 'final v$i = ${i * 2};').join('\n');
      final proseTail = List<String>.generate(
        26,
        (i) => '第 ${i + 1} 行说明：验证长回复底部一键回到本轮开头以及中长代码块底部快捷复制体验。',
      ).join('\n\n');

      final turn = NormalizedTurn(
        turnId: 'turn-code-and-top',
        status: 'completed',
        userMessage: const NormalizedUserMessage(id: 'u-code', text: '展示代码与长说明'),
        assistantText: '```dart\n$codeLines\n```\n\n$proseTail',
      );

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final scrollCtrl = ScrollController();
      addTearDown(scrollCtrl.dispose);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                controller: scrollCtrl,
                child: TurnView(
                  turn: turn,
                  onOpenTerminal: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 26-line code block renders bottom copy pill without forcing user to scroll back to line 1.
      expect(find.byKey(const ValueKey('code-bottom-copy-btn')), findsOneWidget);

      // Scroll to the very bottom of the long reply and tap "回到本轮开头".
      scrollCtrl.jumpTo(scrollCtrl.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(scrollCtrl.offset, greaterThan(300.0));

      final jumpTurnTopBtn =
          find.byKey(const ValueKey('reply-scroll-turn-top-turn-code-and-top'));
      expect(jumpTurnTopBtn, findsOneWidget);
      await tester.tap(jumpTurnTopBtn);
      await tester.pumpAndSettle();

      expect(scrollCtrl.offset, lessThan(120.0));
    },
  );

  testWidgets(
    'Rich source-aware quote preview in ChatComposerDock jumps back to quoted turn and floating prev-turn droplet triggers step navigation',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      // Seed active turns so ChatComposerDock knows conversation is non-empty.
      // ignore: invalid_use_of_protected_member
      ctrl.state = ctrl.state.copyWith(
        activeSessionId: 'sess-nav-1',
        turns: const [
          NormalizedTurn(
            turnId: 'turn-1',
            status: 'completed',
            userMessage: NormalizedUserMessage(id: 'u1', text: '第一轮问题'),
            assistantText: '第一轮回答',
          ),
          NormalizedTurn(
            turnId: 'turn-2',
            status: 'completed',
            userMessage: NormalizedUserMessage(id: 'u2', text: '第二轮问题'),
            assistantText: '第二轮回答',
          ),
        ],
      );

      final textCtrl = GrassBagComposerTextController();
      final focusNode = FocusNode();
      addTearDown(textCtrl.dispose);
      addTearDown(focusNode.dispose);

      String? jumpedTurnId;
      var prevTurnTapped = 0;

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: ChatComposerDock(
                  controller: textCtrl,
                  focusNode: focusNode,
                  onOpenTerminal: () {},
                  showScrollToBottom: true,
                  onScrollToBottom: () {},
                  onJumpPreviousTurn: () => prevTurnTapped++,
                  onOpenTurnOutline: () {},
                  onJumpToTurn: (id) => jumpedTurnId = id,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1. Floating previous-turn droplet renders alongside scroll-to-bottom droplet and fires callback.
      final prevDroplet = find.byKey(const ValueKey('scroll-prev-turn-droplet'));
      expect(prevDroplet, findsOneWidget);
      await tester.tap(prevDroplet);
      await tester.pumpAndSettle();
      expect(prevTurnTapped, 1);

      // 2. Insert a rich source-tagged quote and verify tapping the quote card jumps to turn-2!
      ctrl.insertComposerQuote(
        '第二轮核心结论摘要',
        sourceLabel: 'AI 回复',
        turnId: 'turn-2',
        requestFocus: false,
        showFeedbackToast: false,
      );
      await tester.pumpAndSettle();

      expect(find.text('AI 回复'), findsOneWidget);
      expect(find.textContaining('第二轮核心结论摘要'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('composer-quote-jump-target')));
      await tester.pumpAndSettle();
      expect(jumpedTurnId, 'turn-2');
    },
  );
}
