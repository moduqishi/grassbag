import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/thinking_process_timeline.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ThinkingScrollTestController extends GrassBagController {
  @override
  Future<void> probeAndRefreshHost(String id) async {}

  @override
  Future<Map<String, dynamic>> loadToolDetail(
    String callId, {
    bool forceRefresh = false,
  }) async {
    return {
      'name': 'read_file',
      'status': 'ok',
      'args': {
        'file_path': 'app/lib/ui/chat/turn_process_widget.dart',
        'start_line': 1,
        'end_line': 42,
      },
      'argsText': 'file_path: app/lib/ui/chat/turn_process_widget.dart',
      'outputText': 'class _TurnProcessBlock extends StatefulWidget {\n'
          '  // 工具详情返回结果\n'
          '  final String callId = "$callId";\n'
          '}',
    };
  }

  void seedTurns(
    List<NormalizedTurn> turns, {
    required String sessionId,
    bool isStreaming = false,
    bool bumpJump = true,
  }) {
    final host = state.localHost.copyWith(online: true, bridged: true);
    state = state.copyWith(
      onboardingCompleted: true,
      glassTier: GrassBagGlassTier.solid,
      nativeStatusHydrated: true,
      initialDomainsHydrated: true,
      connectionPhase: ConnectionPhase.connected,
      hosts: [host],
      activeSessionId: sessionId,
      modelName: 'Test Reasoning Model',
      sessions: [ChatSessionItem(id: sessionId, title: '思考体验测试', group: '今天')],
      turns: turns,
      isStreaming: isStreaming,
      sessionJumpSignal: bumpJump ? state.sessionJumpSignal + 1 : state.sessionJumpSignal,
      streamTick: state.streamTick + 1,
    );
  }

  void updateLastTurn(
    NormalizedTurn updated, {
    bool isStreaming = true,
  }) {
    final turns = List<NormalizedTurn>.of(state.turns);
    turns[turns.length - 1] = updated;
    state = state.copyWith(
      turns: turns,
      isStreaming: isStreaming,
      streamTick: state.streamTick + 1,
    );
  }
}

ScrollPosition _findChatScrollPosition(WidgetTester tester) {
  for (final el in find.byType(Scrollable).evaluate()) {
    final st = (el as StatefulElement).state as ScrollableState;
    if (st.position.axis == Axis.vertical &&
        st.widget.controller != null &&
        st.position.maxScrollExtent >= 0) {
      final ctx = el.findAncestorWidgetOfExactType<CustomScrollView>();
      if (ctx != null) return st.position;
    }
  }
  fail('Expected vertical chat CustomScrollView ScrollPosition');
}

List<NormalizedTurn> _historyPrefixTurns(int count) {
  return [
    for (var i = 0; i < count; i++)
      NormalizedTurn(
        turnId: 'hist-$i',
        stableKey: 'hist-$i',
        status: 'completed',
        userMessage: NormalizedUserMessage(id: 'u-hist-$i', text: '历史问题 $i：请简述模块职责。'),
        steps: [
          ReasoningStep(
            id: 'r-hist-$i',
            text: List<String>.generate(
              14,
              (j) => '历史第 $i 轮思考第 ${j + 1} 行：核对模块 $i 的状态流转与边界条件。',
            ).join('\n'),
            collapsedPreview: '核对模块 $i 的状态流转',
            durationMs: 2100 + i * 200,
          ),
          ToolStep(
            callId: 't-hist-$i',
            name: 'read_file',
            title: 'read_file · app/lib/module_$i.dart',
            status: 'ok',
            summary: '120 lines',
            durationMs: 18,
          ),
        ],
        assistantText: '历史回答 $i：\n'
            '模块 $i 负责管理对应业务状态与渲染。\n'
            '保持清晰的边界，确保滚动和动画稳定流畅。',
      ),
  ];
}

Future<_ThinkingScrollTestController> _pumpShell(
  WidgetTester tester, {
  Size screenSize = const Size(390, 844),
  Brightness brightness = Brightness.dark,
  bool reduceMotion = false,
}) async {
  GrassBagController.disableAutoAppUpdateCheck = true;
  SharedPreferences.setMockInitialValues({});
  GrassBagStorage.instance.resetCacheForTest();

  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = screenSize;
  tester.view.viewInsets = FakeViewPadding.zero;
  tester.view.viewPadding = const FakeViewPadding(top: 47, bottom: 34);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    tester.view.resetViewInsets();
    tester.view.resetViewPadding();
  });

  final ctrl = _ThinkingScrollTestController();
  await tester.pumpWidget(
    ProviderScope(
      overrides: [appProvider.overrideWith((_) => ctrl)],
      child: MediaQuery(
        data: MediaQueryData(
          size: screenSize,
          padding: const EdgeInsets.only(top: 47, bottom: 34),
          viewPadding: const EdgeInsets.only(top: 47, bottom: 34),
          disableAnimations: reduceMotion,
        ),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme(),
          home: const GrassBagShell(),
        ),
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 80));
  return ctrl;
}

Future<void> _pumpFrames(WidgetTester tester, int count, {int stepMs = 16}) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(Duration(milliseconds: stepMs));
  }
}

Future<void> _scrollWidgetIntoReadingCenter(
  WidgetTester tester,
  ScrollPosition pos,
  Finder finder, {
  double targetY = 380.0,
}) async {
  for (var attempt = 0; attempt < 6; attempt++) {
    if (finder.evaluate().isEmpty) {
      // Scroll gently downward/upward until sliver materializes it.
      pos.jumpTo((pos.pixels - 360.0).clamp(pos.minScrollExtent, pos.maxScrollExtent));
      await _pumpFrames(tester, 4);
      continue;
    }
    final centerY = tester.getCenter(finder).dy;
    final delta = centerY - targetY;
    if (delta.abs() <= 24.0) return;
    final next = (pos.pixels + delta).clamp(pos.minScrollExtent, pos.maxScrollExtent);
    if ((next - pos.pixels).abs() <= 1.0) return;
    pos.jumpTo(next);
    await _pumpFrames(tester, 4);
  }
}

Future<void> _teardownShell(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 20));
}

void main() {
  group('Thinking UX scroll coordination & interaction polish (Item #324)', () {
    test('buildLiveStreamingPreview slices long tail safely without broken UTF-16 surrogates or mid-word chop', () {
      final longText =
          'Analyzing architecture across multiple subsystems: '
          '${'tokenization_and_streaming_pipeline ' * 5}'
          '🚀🎉 verifying smooth scroll follow behavior at tail.';
      final preview = buildLiveStreamingPreview(
        [ReasoningStep(id: 'r-utf', text: longText, collapsedPreview: '')],
        displayTitleFor: (s) => s.title,
        verbFor: (n) => n,
      );
      expect(preview, isNotNull);
      expect(preview!.text.startsWith('…'), isTrue);
      // Verify no unpaired UTF-16 surrogate code units exist.
      final units = preview.text.codeUnits;
      for (var i = 0; i < units.length; i++) {
        final cu = units[i];
        if (cu >= 0xD800 && cu <= 0xDBFF) {
          expect(i + 1 < units.length, isTrue);
          expect(units[i + 1], inInclusiveRange(0xDC00, 0xDFFF));
          i++;
        } else {
          expect(cu < 0xDC00 || cu > 0xDFFF, isTrue);
        }
      }
      expect(preview.text, contains('verifying smooth scroll follow behavior at tail.'));
    });

    testWidgets(
      '1. Expanding live streaming thinking (via live ticker & via collapsed live preview) smoothly glides to latest tail and maintains live auto-follow',
      (tester) async {
        final ctrl = await _pumpShell(tester);
        try {
          String makeReasoning(int lines) => List<String>.generate(
                lines,
                (i) => '实时推理第 ${i + 1} 步：检查滚动容器尺寸变化与流式贴底跟随状态机逻辑。',
              ).join('\n');

          final initialLiveTurn = NormalizedTurn(
            turnId: 'live-expand-1',
            stableKey: 'live-expand-1',
            status: 'streaming',
            userMessage: const NormalizedUserMessage(id: 'u-live-1', text: '分析滚动跟随'),
            steps: [
              ReasoningStep(
                id: 'r-live-1',
                text: makeReasoning(26),
                collapsedPreview: '实时推理第 1 步',
              ),
            ],
          );

          ctrl.seedTurns(
            [..._historyPrefixTurns(4), initialLiveTurn],
            sessionId: 'sess-live-expand',
            isStreaming: true,
          );
          await _pumpFrames(tester, 30);

          final pos = _findChatScrollPosition(tester);
          expect(pos.extentAfter, lessThan(4.0));
          final preExpandMax = pos.maxScrollExtent;

          // 1a. Tap live ticker to expand full live thinking.
          final ticker = find.byKey(const ValueKey('thinking-live-ticker'));
          expect(ticker, findsOneWidget);
          await tester.tap(ticker);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 32));

          // Height grows substantially and latest line (> line 18!) is NOT hidden behind clip!
          expect(
            find.textContaining('实时推理第 26 步', findRichText: true),
            findsOneWidget,
          );
          expect(find.byKey(const ValueKey('thinking-expand-rest-r-live-1')), findsNothing);

          // Sample mid-flight frames: scroll smoothly advances instead of stalling at top.
          await _pumpFrames(tester, 30);
          expect(pos.maxScrollExtent, greaterThan(preExpandMax + 250.0));
          expect(
            pos.extentAfter,
            lessThan(4.0),
            reason: 'Expanding live thinking must smoothly scroll to the latest position',
          );

          // 1b. Continue streaming more reasoning tokens -> auto-follow MUST stay active!
          ctrl.updateLastTurn(
            initialLiveTurn.copyWith(
              steps: [
                ReasoningStep(
                  id: 'r-live-1',
                  text: makeReasoning(38),
                  collapsedPreview: '实时推理第 1 步',
                ),
              ],
            ),
            isStreaming: true,
          );
          await _pumpFrames(tester, 30);
          expect(
            find.textContaining('实时推理第 38 步', findRichText: true),
            findsOneWidget,
          );
          expect(
            pos.extentAfter,
            lessThan(4.0),
            reason: 'Subsequent streaming reasoning tokens must continue auto-following at bottom',
          );

          // 1c. Collapse live thinking to 1-2 line live preview, scroll slightly up, then tap live preview to expand -> glides back to latest tail!
          final collapseLiveBtn = find.byKey(const ValueKey('thinking-collapse-live-r-live-1'));
          expect(collapseLiveBtn, findsOneWidget);
          await tester.tap(collapseLiveBtn);
          await _pumpFrames(tester, 25);

          await tester.tap(find.text('正在深度思考…'));
          await _pumpFrames(tester, 25);
          final livePreview = find.byKey(const ValueKey('process-live-preview-live-expand-1'));
          expect(livePreview, findsOneWidget);

          // Tap live preview to expand while streaming -> must glide to bottom & stay pinned!
          await tester.tap(livePreview);
          await _pumpFrames(tester, 35);
          expect(pos.extentAfter, lessThan(4.0));
          expect(tester.takeException(), isNull);
        } finally {
          await _teardownShell(tester);
        }
      },
    );

    testWidgets(
      '2. Manual upward drag during expanded live thinking yields scroll ownership immediately; scrolling back to bottom resumes live auto-follow',
      (tester) async {
        final ctrl = await _pumpShell(tester);
        try {
          String makeReasoning(int lines) => List<String>.generate(
                lines,
                (i) => '深度思考第 ${i + 1} 段：逐步核对用户手势优先级与粘性跟随解锁阈值。',
              ).join('\n');

          final liveTurn = NormalizedTurn(
            turnId: 'live-drag-1',
            stableKey: 'live-drag-1',
            status: 'streaming',
            userMessage: const NormalizedUserMessage(id: 'u-drag-1', text: '测试手动上滑不抢屏'),
            steps: [
              ReasoningStep(
                id: 'r-drag-1',
                text: makeReasoning(32),
                collapsedPreview: '深度思考第 1 段',
              ),
            ],
          );

          ctrl.seedTurns(
            [..._historyPrefixTurns(4), liveTurn],
            sessionId: 'sess-live-drag',
            isStreaming: true,
          );
          await _pumpFrames(tester, 30);

          // Expand live thinking and let it glide to bottom.
          await tester.tap(find.byKey(const ValueKey('thinking-live-ticker')));
          await _pumpFrames(tester, 35);
          final pos = _findChatScrollPosition(tester);
          expect(pos.extentAfter, lessThan(4.0));

          // User manually drags upward (finger moves downward) to read earlier thinking!
          await tester.dragFrom(const Offset(195, 280), const Offset(0, 380));
          await _pumpFrames(tester, 20);
          final userReadingPixels = pos.pixels;
          expect(pos.extentAfter, greaterThan(180.0));

          // New streaming tokens arrive -> MUST NOT fight user or pull back to bottom!
          ctrl.updateLastTurn(
            liveTurn.copyWith(
              steps: [
                ReasoningStep(
                  id: 'r-drag-1',
                  text: makeReasoning(44),
                  collapsedPreview: '深度思考第 1 段',
                ),
              ],
            ),
            isStreaming: true,
          );
          await _pumpFrames(tester, 25);
          expect(
            (pos.pixels - userReadingPixels).abs(),
            lessThan(3.0),
            reason: 'Streaming tokens must NEVER steal scroll position after user scrolled upward',
          );

          // User scrolls back down to the bottom -> auto-follow naturally re-engages!
          for (var i = 0; i < 4 && pos.extentAfter > 16.0; i++) {
            await tester.dragFrom(const Offset(195, 580), const Offset(0, -420));
            await _pumpFrames(tester, 15);
          }
          expect(pos.extentAfter, lessThan(20.0));

          // Next streaming chunk now smoothly auto-follows at bottom again!
          ctrl.updateLastTurn(
            liveTurn.copyWith(
              steps: [
                ReasoningStep(
                  id: 'r-drag-1',
                  text: makeReasoning(52),
                  collapsedPreview: '深度思考第 1 段',
                ),
              ],
            ),
            isStreaming: true,
          );
          await _pumpFrames(tester, 30);
          expect(
            pos.extentAfter,
            lessThan(4.0),
            reason: 'Returning to bottom must seamlessly resume live auto-follow',
          );
          expect(tester.takeException(), isNull);
        } finally {
          await _teardownShell(tester);
        }
      },
    );

    testWidgets(
      '3. Expanding historical completed thinking never yanks viewport to the bottom of the chat',
      (tester) async {
        final ctrl = await _pumpShell(tester);
        try {
          ctrl.seedTurns(
            _historyPrefixTurns(6),
            sessionId: 'sess-historical-expand',
            isStreaming: false,
          );
          await _pumpFrames(tester, 35);
          final pos = _findChatScrollPosition(tester);
          expect(pos.extentAfter, lessThan(4.0));

          // 3a. Scroll up to an earlier historical turn (hist-1) and expand its thinking.
          await tester.dragFrom(const Offset(195, 220), const Offset(0, 620));
          await _pumpFrames(tester, 20);
          await tester.dragFrom(const Offset(195, 220), const Offset(0, 520));
          await _pumpFrames(tester, 20);

          final hist1Header = find.text('已思考 2.3s · 1 步');
          expect(hist1Header, findsOneWidget);
          final pixelsBeforeHistExpand = pos.pixels;
          final extentAfterBefore = pos.extentAfter;
          expect(extentAfterBefore, greaterThan(300.0));

          await tester.tap(hist1Header);
          await _pumpFrames(tester, 35);

          // Must NOT yank user to the bottom of the chat!
          expect(pos.extentAfter, greaterThan(300.0));
          expect(
            (pos.pixels - pixelsBeforeHistExpand).abs(),
            lessThan(220.0),
            reason: 'Expanding historical turn must stay anchored near that turn, not jump to bottom',
          );
          expect(
            find.textContaining('历史第 1 轮思考第 1 行', findRichText: true),
            findsOneWidget,
          );

          // 3b. Scroll to very bottom of Turn 5 (idle at bottom), then expand Turn 4 above it:
          // idle bottom-snap MUST be suppressed so Turn 4 isn't pushed off the top!
          pos.jumpTo(pos.maxScrollExtent);
          await _pumpFrames(tester, 15);
          expect(pos.extentAfter, lessThan(2.0));

          final hist4Header = find.text('已思考 2.9s · 1 步');
          if (hist4Header.evaluate().isNotEmpty) {
            final preY = tester.getTopLeft(hist4Header).dy;
            if (preY >= 70 && preY <= 620) {
              final preMax = pos.maxScrollExtent;
              await tester.tap(hist4Header);
              await _pumpFrames(tester, 35);
              expect(pos.maxScrollExtent, greaterThan(preMax + 100.0));
              // Header must still remain visible on screen (NOT shoved off the top by idle bottom-snap!).
              final postY = tester.getTopLeft(hist4Header).dy;
              expect(postY, greaterThanOrEqualTo(40.0));
              expect(postY, lessThan(680.0));
            }
          }
          expect(tester.takeException(), isNull);
        } finally {
          await _teardownShell(tester);
        }
      },
    );

    testWidgets(
      '4. Collapsing long expanded thinking from bottom "^ 收起" smoothly anchors header cleanly in viewport',
      (tester) async {
        final ctrl = await _pumpShell(tester);
        try {
          final longThinking = List<String>.generate(
            48,
            (i) => '长思考步骤 ${i + 1}：详细审计时间轴展开与收起后的视口锚定计算逻辑。',
          ).join('\n');

          final longTurn = NormalizedTurn(
            turnId: 'turn-long-collapse',
            stableKey: 'turn-long-collapse',
            status: 'completed',
            userMessage: const NormalizedUserMessage(id: 'u-lc', text: '长思考底部收起测试'),
            steps: [
              ReasoningStep(
                id: 'r-lc-1',
                text: longThinking,
                collapsedPreview: '长思考步骤 1',
                durationMs: 5400,
              ),
              const ToolStep(
                callId: 't-lc-1',
                name: 'read_file',
                title: 'read_file · app/lib/ui/chat/turn_process_widget.dart',
                status: 'ok',
                summary: '240 lines',
              ),
            ],
            assistantText: List<String>.generate(
              18,
              (i) => '正式回答第 ${i + 1} 段：验证收起长思考后视口稳稳停留在摘要行与正文开头。',
            ).join('\n\n'),
          );

          ctrl.seedTurns(
            [..._historyPrefixTurns(2), longTurn],
            sessionId: 'sess-long-collapse',
            isStreaming: false,
          );
          ctrl.toggleTurnProcessFor(longTurn.stableKey, currentlyOpen: false);
          await _pumpFrames(tester, 30);

          final pos = _findChatScrollPosition(tester);
          final expandRest = find.byKey(const ValueKey('thinking-expand-rest-r-lc-1'));
          await _scrollWidgetIntoReadingCenter(tester, pos, expandRest);
          expect(expandRest, findsOneWidget);
          await tester.tap(expandRest);
          await _pumpFrames(tester, 20);

          // Scroll down so the process bottom collapse button sits cleanly in reading area
          // while the top header is scrolled well off-screen above the viewport.
          final bottomCollapse = find.byKey(const ValueKey('process-bottom-collapse-turn-long-collapse'));
          await _scrollWidgetIntoReadingCenter(tester, pos, bottomCollapse, targetY: 460.0);
          expect(bottomCollapse, findsOneWidget);
          final headerFinder = find.text('已思考 5.4s · 1 步');
          if (headerFinder.evaluate().isNotEmpty) {
            expect(tester.getTopLeft(headerFinder).dy, lessThan(-100.0));
          }

          await tester.tap(bottomCollapse);
          await _pumpFrames(tester, 45);

          // Thinking collapsed cleanly and header is anchored cleanly inside safe reading zone!
          expect(find.byKey(const ValueKey('thinking-expanded-card')), findsNothing);
          expect(headerFinder, findsOneWidget);
          final postHeaderY = tester.getTopLeft(headerFinder).dy;
          expect(postHeaderY, greaterThanOrEqualTo(60.0));
          expect(postHeaderY, lessThanOrEqualTo(320.0));
          expect(tester.takeException(), isNull);
        } finally {
          await _teardownShell(tester);
        }
      },
    );

    testWidgets(
      '5. Thinking completion auto-folds cleanly into streaming answer prose with zero bounce and continuous bottom follow',
      (tester) async {
        final ctrl = await _pumpShell(tester);
        try {
          final reasoningText = List<String>.generate(
            24,
            (i) => '推理阶段第 ${i + 1} 行：思考完成后自动收起并平滑过渡到回答正文。',
          ).join('\n');

          final liveTurn = NormalizedTurn(
            turnId: 'turn-auto-fold-prose',
            stableKey: 'turn-auto-fold-prose',
            status: 'streaming',
            userMessage: const NormalizedUserMessage(id: 'u-af', text: '思考完自动切入正文'),
            steps: [
              ReasoningStep(
                id: 'r-af-1',
                text: reasoningText,
                collapsedPreview: '推理阶段第 1 行',
              ),
            ],
          );

          ctrl.seedTurns(
            [..._historyPrefixTurns(4), liveTurn],
            sessionId: 'sess-auto-fold-prose',
            isStreaming: true,
          );
          await _pumpFrames(tester, 25);

          // Expand live thinking while streaming, verify pinned at bottom.
          await tester.tap(find.byKey(const ValueKey('thinking-live-ticker')));
          await _pumpFrames(tester, 30);
          final pos = _findChatScrollPosition(tester);
          expect(pos.extentAfter, lessThan(4.0));

          // First prose tokens arrive while still streaming -> thinking MUST auto-fold!
          ctrl.updateLastTurn(
            liveTurn.copyWith(
              steps: [
                ReasoningStep(
                  id: 'r-af-1',
                  text: reasoningText,
                  collapsedPreview: '推理阶段第 1 行',
                  durationMs: 3600,
                ),
              ],
              assistantText: '第一段正式回答已经开始流式输出。\n\n第二段正文继续推进，验证自动收起思考后不丢贴底跟随。',
            ),
            isStreaming: true,
          );
          await _pumpFrames(tester, 35);

          expect(find.byKey(const ValueKey('thinking-expanded-card')), findsNothing);
          expect(find.text('已思考 3.6s'), findsOneWidget);
          expect(pos.extentAfter, lessThan(4.0));

          // Stream a large multi-paragraph prose continuation -> MUST keep auto-following!
          final fullProse = List<String>.generate(
            14,
            (i) => '正式回答第 ${i + 1} 段：思考折叠完成后，正文流式输出依然保持丝滑贴底追随。',
          ).join('\n\n');
          ctrl.updateLastTurn(
            liveTurn.copyWith(
              steps: [
                ReasoningStep(
                  id: 'r-af-1',
                  text: reasoningText,
                  collapsedPreview: '推理阶段第 1 行',
                  durationMs: 3600,
                ),
              ],
              assistantText: fullProse,
            ),
            isStreaming: true,
          );
          await _pumpFrames(tester, 40);
          expect(pos.extentAfter, lessThan(4.0));

          // Turn settles to completed.
          ctrl.updateLastTurn(
            liveTurn.copyWith(
              status: 'completed',
              steps: [
                ReasoningStep(
                  id: 'r-af-1',
                  text: reasoningText,
                  collapsedPreview: '推理阶段第 1 行',
                  durationMs: 3600,
                ),
              ],
              assistantText: fullProse,
            ),
            isStreaming: false,
          );
          await _pumpFrames(tester, 50);
          expect(find.byKey(const ValueKey('thinking-expanded-card')), findsNothing);
          expect(pos.extentAfter, lessThan(4.0));
          expect(tester.takeException(), isNull);
        } finally {
          await _teardownShell(tester);
        }
      },
    );

    testWidgets(
      '6. Multi-segment thinking + rapid streaming chunks preserve segment toggles, tool detail toggles, and growing read-burst expansion without state bounce',
      (tester) async {
        final ctrl = await _pumpShell(tester);
        try {
          List<NormalizedStep> buildSteps({
            required int readBurstCount,
            required String r2Suffix,
          }) {
            return [
              const ReasoningStep(
                id: 'r-hf-1',
                text: '第一段历史思考：分析代码结构并准备批量读取文件。',
                collapsedPreview: '第一段历史思考',
                durationMs: 1200,
              ),
              for (var i = 1; i <= readBurstCount; i++)
                ToolStep(
                  callId: 't-burst-$i',
                  name: 'read_file',
                  title: 'read_file · app/lib/file_$i.dart',
                  status: 'ok',
                  summary: '${40 + i * 10} lines',
                  durationMs: 15,
                ),
              ReasoningStep(
                id: 'r-hf-2',
                text: '第二段进行中思考：持续汇总文件分析结果 $r2Suffix',
                collapsedPreview: '第二段进行中思考',
              ),
            ];
          }

          final baseTurn = NormalizedTurn(
            turnId: 'turn-hf-1',
            stableKey: 'turn-hf-1',
            status: 'streaming',
            userMessage: const NormalizedUserMessage(id: 'u-hf', text: '高频流式稳定性测试'),
            steps: buildSteps(readBurstCount: 6, r2Suffix: 'chunk-0'),
          );

          ctrl.seedTurns([baseTurn], sessionId: 'sess-hf', isStreaming: true);
          await _pumpFrames(tester, 25);

          // 1. Expand earlier Reasoning 1 segment during live streaming.
          final seg1Toggle = find.byKey(const ValueKey('thinking-seg-toggle-r-hf-1'));
          expect(seg1Toggle, findsOneWidget);
          await tester.tap(seg1Toggle);
          await _pumpFrames(tester, 15);
          expect(
            find.textContaining('第一段历史思考：分析代码结构', findRichText: true),
            findsOneWidget,
          );

          // 2. Expand the 6-item read burst group.
          final burstToggle = find.byKey(const ValueKey('burst-toggle-t-burst-1'));
          expect(burstToggle, findsOneWidget);
          await tester.ensureVisible(burstToggle);
          await _pumpFrames(tester, 10);
          await tester.tap(burstToggle);
          await _pumpFrames(tester, 15);
          expect(find.byKey(const ValueKey('tool-frameless-t-burst-5')), findsOneWidget);

          // 3. Open tool detail for t-burst-1.
          final tool1 = find.byKey(const ValueKey('tool-frameless-t-burst-1'));
          await tester.ensureVisible(tool1);
          await _pumpFrames(tester, 10);
          await tester.tap(tool1);
          await _pumpFrames(tester, 20);
          expect(find.byKey(const ValueKey('tool-detail-well-t-burst-1')), findsOneWidget);

          // 4. Hammer rapid streaming updates (including growing burst 6 -> 7 -> 8!)
          //    Every toggled state MUST stay rock-solid with zero bounce-back!
          for (var tick = 1; tick <= 6; tick++) {
            ctrl.updateLastTurn(
              baseTurn.copyWith(
                steps: buildSteps(
                  readBurstCount: tick >= 3 ? 7 : 6,
                  r2Suffix: 'chunk-$tick ${'补充流式推理内容 ' * tick}',
                ),
              ),
              isStreaming: true,
            );
            await tester.pump(const Duration(milliseconds: 16));
          }
          await _pumpFrames(tester, 15);

          expect(
            find.textContaining('第一段历史思考：分析代码结构', findRichText: true),
            findsOneWidget,
            reason: 'Expanded earlier reasoning segment must not collapse on rapid streaming updates',
          );
          expect(
            find.byKey(const ValueKey('tool-frameless-t-burst-7')),
            findsOneWidget,
            reason: 'Growing read burst (6 -> 7) must keep _ToolBurstGroupRow expanded without remount reset',
          );
          expect(
            find.byKey(const ValueKey('tool-detail-well-t-burst-1')),
            findsOneWidget,
            reason: 'Expanded tool detail well must stay open across rapid streaming updates',
          );

          // 5. Collapse ONLY t-burst-1 detail via its bottom collapse button.
          final toolBottomCollapse = find.byKey(const ValueKey('tool-bottom-collapse-t-burst-1'));
          await tester.ensureVisible(toolBottomCollapse);
          await _pumpFrames(tester, 10);
          await tester.tap(toolBottomCollapse);
          await _pumpFrames(tester, 25);
          expect(find.byKey(const ValueKey('tool-detail-well-t-burst-1')), findsNothing);
          expect(
            find.textContaining('第一段历史思考：分析代码结构', findRichText: true),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        } finally {
          await _teardownShell(tester);
        }
      },
    );
  });
}
