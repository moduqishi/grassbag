import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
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

  group('Conversation & Daily UX Overhaul', () {
    test('showError uses readable headline, toasts dedupe & allow user ok, and New-Chat outbox restores cleanly', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      // 1. Raw SocketException never leaks into the toast headline, while detail stays inspectable.
      ctrl.showError(
        '发送消息失败',
        error: Exception('SocketException: Connection refused (OS Error: Connection refused, errno = 61)'),
      );
      final errToast = container.read(appProvider).toast;
      expect(errToast, isNotNull);
      expect(errToast!.text, isNot(contains('SocketException')));
      expect(errToast.detail, contains('SocketException'));

      // 2. Identical rapid toast deduplicates cleanly, while explicit user ToastTone.ok still renders.
      final firstId = errToast.id;
      ctrl.showToast(errToast.text, tone: ToastTone.error, detail: errToast.detail);
      expect(container.read(appProvider).toast?.id, firstId);

      ctrl.showToast('已复制', tone: ToastTone.ok);
      expect(container.read(appProvider).toast?.text, '已复制');

      // 3. Restoring a New-Chat outbox entry switches off existing session, restores draft, and clears outbox!
      ctrl.state = container.read(appProvider).copyWith(
            activeSessionId: 'sess-existing-1',
            sessions: const [
              ChatSessionItem(id: 'sess-existing-1', title: '旧会话', group: '今天'),
            ],
            pendingOutbox: [
              PendingOutboxItem(
                id: 'ob-new-1',
                hostId: container.read(appProvider).activeHostId,
                sessionId: '',
                text: '新建对话的未发送草稿',
                mode: 'auto',
                status: 'failed',
                updatedAtMs: DateTime.now().millisecondsSinceEpoch,
              ),
            ],
          );
      final entry = container.read(appProvider).pendingOutbox.first;
      ctrl.restoreOutboxEntryToDraft(entry);

      expect(container.read(appProvider).activeSessionId, isNull);
      expect(ctrl.getComposerDraftForActiveHost(), '新建对话的未发送草稿');
      expect(container.read(appProvider).unsentOutboxForActiveHost, isEmpty);
    });

    testWidgets('TurnView shows live streaming footer with t/s, stalled sync+stop row, accurate thinking duration & Continue on partial error', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = container.read(appProvider).copyWith(
            isStreaming: true,
            streamStalled: true,
            sessionTelemetry: const SessionTelemetry(
              livePhase: 'streaming',
              liveTps: 42.3,
            ),
          );

      final streamingTurn = NormalizedTurn(
        turnId: 'turn-live-ux',
        stableKey: 'turn-live-ux',
        status: 'streaming',
        userMessage: NormalizedUserMessage(
          id: 'u-live',
          text: '解释流式渲染优化',
          createdAt: DateTime.now().millisecondsSinceEpoch - 4000,
        ),
        assistantText: '这里正在实时流式输出核心原理解析。',
      );

      const settledReasonTurn = NormalizedTurn(
        turnId: 'turn-reason-dur',
        stableKey: 'turn-reason-dur',
        status: 'completed',
        userMessage: NormalizedUserMessage(id: 'u-dur', text: '分析耗时'),
        steps: [
          ReasoningStep(
            id: 'r-dur-1',
            text: '短暂思考两秒。',
            collapsedPreview: '短暂思考两秒。',
            durationMs: 2100,
          ),
          ToolStep(
            callId: 't-dur-1',
            name: 'read_file',
            title: 'read_file · main.dart',
            status: 'ok',
            summary: 'ok',
          ),
        ],
        assistantText: '已完成分析。',
        usage: TurnUsage(
          inputTokens: 100,
          outputTokens: 80,
          durationMs: 28500,
        ),
      );

      const partialErrorTurn = NormalizedTurn(
        turnId: 'turn-partial-err',
        stableKey: 'turn-partial-err',
        status: 'error',
        errorMessage: 'upstream rate limit',
        userMessage: NormalizedUserMessage(id: 'u-perr', text: '写一份详细报告'),
        assistantText: '第一部分已经输出完毕，但中途触发了限流。',
      );

      await tester.pumpWidget(
        _wrapTestApp(
          SingleChildScrollView(
            child: Column(
              children: [
                TurnView(turn: streamingTurn, onOpenTerminal: () {}, isLastTurn: false),
                TurnView(turn: settledReasonTurn, onOpenTerminal: () {}, isLastTurn: false),
                TurnView(turn: partialErrorTurn, onOpenTerminal: () {}, isLastTurn: true),
              ],
            ),
          ),
          container: container,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));

      // 1. Live streaming footer appears even after prose begins, with live t/s!
      expect(find.byKey(const ValueKey('live-stream-footer-row')), findsOneWidget);
      expect(find.text('正在生成'), findsOneWidget);
      expect(find.text('42 t/s'), findsOneWidget);

      // 2. Stalled row shows both Sync and Stop controls!
      expect(find.byKey(const ValueKey('stalled-stream-sync-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('stalled-stream-stop-btn')), findsOneWidget);

      // 3. Thinking label reports pure reasoning duration (2.1s), NEVER total wall-clock 28.5s!
      expect(find.textContaining('已思考 2.1s'), findsOneWidget);
      expect(find.textContaining('已思考 28.5s'), findsNothing);

      // 4. Partial-output error turn surfaces '继续生成' right next to '重新发送'!
      expect(find.text('继续生成'), findsOneWidget);
      expect(find.text('重新发送'), findsOneWidget);

      // Cleanly dispose streaming turn tickers/timers.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('TurnView highlights search matches inside text/code, expands long quotes, collapses large tables & offers CSV + Copy Plain Text', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final tableRows = [
        for (var i = 1; i <= 30; i++) '| 项目 $i | 数值 $i |',
      ].join('\n');
      final longQuoteTurn = NormalizedTurn(
        turnId: 'turn-read-ux',
        stableKey: 'turn-read-ux',
        status: 'completed',
        userMessage: const NormalizedUserMessage(
          id: 'u-quote-long',
          text: '> 第一行很长的引用上下文 SQLite 缓存\n> 第二行引用详情\n> 第三行引用详情\n> 第四行之前会被永久截断\n> 第五行详细说明\n\n请帮我解释一下。',
        ),
        assistantText: '这是关于 SQLite 架构的说明，详情见 `app/lib/main.dart:42`：\n\n'
            '| 名称 | 值 |\n| --- | --- |\n$tableRows\n\n'
            '```dart\nfinal db = openSqliteDb();\n```',
      );

      await tester.pumpWidget(
        _wrapTestApp(
          GrassBagChatSearchScope(
            query: 'SQLite',
            activeTurnId: 'turn-read-ux',
            child: SingleChildScrollView(
              child: TurnView(
                turn: longQuoteTurn,
                onOpenTerminal: () {},
              ),
            ),
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      // 1. Long 5-line quote with short 1-line body exposes '展开全部' toggle!
      final expandFinder = find.textContaining('展开全部');
      expect(expandFinder, findsOneWidget);
      await tester.tap(expandFinder);
      await tester.pumpAndSettle();
      expect(find.text('收起内容'), findsOneWidget);

      // 1b. Search highlight renders highlighted background spans for 'SQLite'.
      final hasHighlightSpan = tester.widgetList<RichText>(find.byType(RichText)).any((rt) {
        bool found = false;
        rt.text.visitChildren((span) {
          if (span is TextSpan &&
              span.text == 'SQLite' &&
              span.style?.backgroundColor != null) {
            found = true;
            return false;
          }
          return true;
        });
        return found;
      });
      expect(hasHighlightSpan, isTrue);

      // 2. 30-row table collapses to 25 rows with '展开剩余 5 行' + 'CSV' copy pill!
      final expandTableFinder = find.text('展开剩余 5 行');
      expect(expandTableFinder, findsOneWidget);
      expect(find.text('CSV'), findsOneWidget);
      await tester.ensureVisible(expandTableFinder);
      await tester.pumpAndSettle();
      await tester.tap(expandTableFinder);
      await tester.pumpAndSettle();
      expect(find.text('收起表格'), findsOneWidget);

      // 3. Overflow menu exposes '复制纯文本'!
      final moreBtn = find.bySemanticsLabel('更多操作');
      expect(moreBtn, findsOneWidget);
      await tester.ensureVisible(moreBtn);
      await tester.pumpAndSettle();
      await tester.tap(moreBtn);
      await tester.pumpAndSettle();
      expect(find.text('复制纯文本'), findsOneWidget);
    });

    testWidgets('ChatComposerDock supports Turn-0 edit restart toggle, safe Plan Mode confirm sheet, paused queue guidance & Question Card supplemental notes', (tester) async {
      tester.view.physicalSize = const Size(380, 840);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = container.read(appProvider).copyWith(
            connectionPhase: ConnectionPhase.connected,
            hosts: [
              container.read(appProvider).localHost.copyWith(online: true, bridged: true),
            ],
            activeSessionId: 'sess-comp-ux',
            sessions: const [
              ChatSessionItem(id: 'sess-comp-ux', title: '测试对话', group: '今天'),
            ],
            turns: const [
              NormalizedTurn(
                turnId: 't0',
                status: 'completed',
                userMessage: NormalizedUserMessage(id: 'u0', text: '原始首条提问'),
                assistantText: '这是第一轮回复',
              ),
            ],
            planMode: true,
            isStreaming: false,
            queuedMessages: const [
              QueuedMessageItem(
                id: 'q-paused-1',
                text: '这是中断后遗留的待发消息',
                mode: 'queue',
              ),
            ],
          );

      final textCtrl = GrassBagComposerTextController(text: '待编辑内容');
      final focusNode = FocusNode();
      final editNotifier = ValueNotifier<EditingMessageContext?>(null);
      addTearDown(() {
        textCtrl.dispose();
        focusNode.dispose();
        editNotifier.dispose();
      });

      await tester.pumpWidget(
        _wrapTestApp(
          Align(
            alignment: Alignment.bottomCenter,
            child: ChatComposerDock(
              controller: textCtrl,
              focusNode: focusNode,
              editingContextNotifier: editNotifier,
              onOpenTerminal: () {},
            ),
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      // A paused head may be recalled, never removed and resubmitted as if it were a wake.
      expect(find.text('已暂停 · 发新消息继续'), findsOneWidget);
      expect(find.byKey(const ValueKey('queue-resume-send-btn')), findsNothing);
      expect(find.byKey(const ValueKey('queue-recall-next')), findsOneWidget);

      // 2. Tapping Plan Mode pill opens confirmation sheet instead of silently sending execution prompt!
      await tester.tap(find.text('计划模式 · 批准并执行'));
      await tester.pumpAndSettle();
      expect(find.text('批准方案并开始执行'), findsOneWidget);
      expect(find.text('仅退出计划模式'), findsOneWidget);
      // Dismiss confirm sheet cleanly.
      Navigator.of(tester.element(find.text('批准方案并开始执行'))).pop();
      await tester.pumpAndSettle();

      // 3. Stash a Quote card, enter Turn-0 edit mode -> shows '新会话重发' toggle;
      //    cancelling edit mode restores BOTH stashed draft and stashed Quote card!
      ctrl.insertComposerQuote('这段引用不应在退出编辑后丢失', showFeedbackToast: false);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('composer-quote-card')), findsOneWidget);

      editNotifier.value = const EditingMessageContext(
        turnId: 't0',
        originalText: '原始首条提问',
        stashedDraft: '待编辑内容',
        isFirstTurn: true,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('composer-edit-branch-toggle')), findsOneWidget);
      expect(find.text('新会话重发'), findsOneWidget);
      expect(find.byKey(const ValueKey('composer-quote-card')), findsNothing);

      await tester.tap(find.bySemanticsLabel('取消编辑'));
      await tester.pumpAndSettle();
      expect(textCtrl.text, '待编辑内容');
      expect(find.byKey(const ValueKey('composer-quote-card')), findsOneWidget);

      // Only warn about replacing a choice once a choice actually exists.
      ctrl.state = container.read(appProvider).copyWith(
            activeQuestion: const ActiveUserQuestion(
              interactionId: 'q-int-1',
              title: '发布确认',
              prompt: '请选择发布策略',
              options: ['灰度发布', '全量发布'],
              allowFreeText: true,
              multiSelect: false,
            ),
          );
      await tester.pumpAndSettle();
      expect(find.text('或输入其他回答…'), findsOneWidget);
      await tester.tap(find.text('灰度发布'));
      await tester.pumpAndSettle();
      expect(find.text('输入会替换已选答案…'), findsOneWidget);
      expect(find.text('提交选择'), findsOneWidget);

      await tester.pump(const Duration(seconds: 3));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('SessionsSidebar renders 生成中 pill + pinned-first workspace order, and GrassBagShell shows 1-tap Reconnecting recovery pill', (tester) async {
      tester.view.physicalSize = const Size(390, 840);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = container.read(appProvider).copyWith(
            connectionPhase: ConnectionPhase.reconnecting,
            hosts: [
              container.read(appProvider).localHost.copyWith(online: false, bridged: true),
            ],
            sessionGroupMode: SessionGroupMode.workspace,
            workspaces: const [
              WorkspaceItem(id: 'ws-newer', name: 'NewerProj', path: '/tmp/newer', explicit: true),
              WorkspaceItem(id: 'ws-pinned', name: 'PinnedProj', path: '/tmp/pinned', explicit: true),
            ],
            sessions: const [
              ChatSessionItem(
                id: 's-new-1',
                title: '最新普通对话',
                group: '今天',
                workspaceId: 'ws-newer',
                workspaceName: 'NewerProj',
                updatedAt: 2000,
                running: true,
              ),
              ChatSessionItem(
                id: 's-pin-1',
                title: '已置顶核心对话',
                group: '昨天',
                workspaceId: 'ws-pinned',
                workspaceName: 'PinnedProj',
                updatedAt: 1000,
                pinned: true,
              ),
            ],
          );

      // 1. SessionsSidebar shows crisp '生成中' pill and ranks PinnedProj above NewerProj!
      await tester.pumpWidget(
        _wrapTestApp(
          SizedBox(
            width: 320,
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

      expect(find.text('生成中'), findsOneWidget);
      final pinnedY = tester.getTopLeft(find.text('PinnedProj')).dy;
      final newerY = tester.getTopLeft(find.text('NewerProj')).dy;
      expect(pinnedY, lessThan(newerY));

      // 2. GrassBagShell renders top 1-tap Reconnecting recovery pill during ConnectionPhase.reconnecting!
      await tester.pumpWidget(_wrapTestApp(const GrassBagShell(), container: container));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byKey(const ValueKey('top-reconnecting-recovery-pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('top-reconnecting-now-btn')), findsOneWidget);
      expect(find.text('立即重连'), findsOneWidget);

      await tester.pump(const Duration(seconds: 2));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 500));
    });
  });
}
