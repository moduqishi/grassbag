import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/features/jobs_page.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RouteCountObserver extends NavigatorObserver {
  int pushedJobsCount = 0;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    if (route is PageRoute) {
      // Track pushed non-initial page routes (JobsPage pushes a GrassBagPageRoute).
      if (previousRoute != null) {
        pushedJobsCount++;
      }
    }
  }
}

Widget _wrapApp(
  Widget child, {
  required ProviderContainer container,
  List<NavigatorObserver> navigatorObservers = const [],
}) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme(),
      navigatorObservers: navigatorObservers,
      builder: (context, inner) => GlassAccessibilityScope(
        child: inner ?? const SizedBox.shrink(),
      ),
      home: child,
    ),
  );
}

ManagedHost _remoteHost(String id, String name) => ManagedHost(
      id: id,
      name: name,
      address: 'http://192.168.1.99:8767',
      isLocal: false,
      online: false,
      bridged: false,
      latency: '--',
    );

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('R3-B5 Issue #50: In-Chat Search Performance & Throttling', () {
    test('GrassBagInChatSearchCache incrementally scans only changed turns and skips identical content', () {
      final cache = GrassBagInChatSearchCache();
      final historical = <NormalizedTurn>[
        for (var i = 0; i < 12; i++)
          NormalizedTurn(
            turnId: 'hist-$i',
            status: 'completed',
            userMessage: NormalizedUserMessage(id: 'u-$i', text: '历史问题 $i'),
            assistantText: i == 3 ? '历史命中 needle 关键字' : '普通历史回答 $i',
          ),
      ];
      final turns0 = <NormalizedTurn>[
        ...historical,
        const NormalizedTurn(
          turnId: 'stream-1',
          status: 'streaming',
          userMessage: NormalizedUserMessage(id: 'u-s', text: '流式测试'),
          assistantText: '正在输出前半段',
        ),
      ];

      final hits0 = cache.compute(turns0, 'needle');
      expect(hits0, hasLength(1));
      expect(hits0.single.turnId, 'hist-3');
      expect(cache.debugComputeCallCount, 1);
      expect(cache.debugTurnScanCount, 13);

      // Re-invoking with the exact same list reference is an O(1) no-op.
      final hitsSameRef = cache.compute(turns0, 'needle');
      expect(identical(hitsSameRef, hits0), isTrue);
      expect(cache.debugComputeCallCount, 1);
      expect(cache.debugTurnScanCount, 13);

      // New list instance with identical turn content scans 0 turns.
      final hitsClonedList = cache.compute(List<NormalizedTurn>.of(turns0), 'needle');
      expect(hitsClonedList, hasLength(1));
      expect(cache.debugTurnScanCount, 13);

      // Streaming updates ONLY mutate the last turn -> only 1 turn is scanned per compute.
      final turns1 = <NormalizedTurn>[
        ...historical,
        const NormalizedTurn(
          turnId: 'stream-1',
          status: 'streaming',
          userMessage: NormalizedUserMessage(id: 'u-s', text: '流式测试'),
          assistantText: '正在输出前半段，现在包含 needle 关键字',
        ),
      ];
      final hits1 = cache.compute(turns1, 'needle');
      expect(hits1, hasLength(2));
      expect(cache.debugTurnScanCount, 14); // 13 + 1 (historical turns skipped!)

      cache.reset();
      expect(cache.cachedHits, isEmpty);
      expect(cache.cachedNormalizedQuery, isEmpty);
    });

    testWidgets(
      'In-chat search debounces keystrokes, never scans inside build(), and throttles streaming updates at 250ms',
      (tester) async {
        tester.view.physicalSize = const Size(430, 860);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        final hostA = _remoteHost('host-search-a', 'SearchHost');

        final baseTurns = <NormalizedTurn>[
          for (var i = 0; i < 4; i++)
            NormalizedTurn(
              turnId: 't-$i',
              status: 'completed',
              userMessage: NormalizedUserMessage(id: 'u-$i', text: '问题 $i'),
              assistantText: i == 1 ? '包含关键字 alpha 的回答' : '普通文本 $i',
            ),
        ];

        ctrl.state = container.read(appProvider).copyWith(
              activeHostId: hostA.id,
              hosts: [container.read(appProvider).localHost, hostA],
              connectionPhase: ConnectionPhase.disconnected,
              loadingSessions: false,
              activeSessionId: 'sess-search-perf',
              sessions: const [
                ChatSessionItem(id: 'sess-search-perf', title: '搜索性能验证', group: '今天'),
              ],
              turns: baseTurns,
            );

        final shellKey = GlobalKey();
        await tester.pumpWidget(
          _wrapApp(
            GrassBagShell(key: shellKey),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        final shellState = shellKey.currentState! as State<GrassBagShell>;
        expect(debugInChatSearchComputeCountOf(shellState), 0);

        // Open in-chat search via title pill quick-action menu.
        await tester.longPress(find.text('搜索性能验证'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text('搜索'));
        await tester.pumpAndSettle();

        final searchField = find.byType(CupertinoTextField);
        expect(searchField, findsOneWidget);

        // Rapid typing within 120ms debounce window triggers ZERO synchronous scans.
        await tester.enterText(searchField, 'a');
        await tester.pump(const Duration(milliseconds: 30));
        await tester.enterText(searchField, 'al');
        await tester.pump(const Duration(milliseconds: 30));
        await tester.enterText(searchField, 'alpha');
        await tester.pump(const Duration(milliseconds: 30));
        expect(debugInChatSearchComputeCountOf(shellState), 0);

        // After 120ms debounce settles, exactly ONE scan runs.
        await tester.pump(const Duration(milliseconds: 120));
        await tester.pump();
        expect(debugInChatSearchComputeCountOf(shellState), 1);
        expect(debugInChatSearchTurnScanCountOf(shellState), 4);
        expect(find.text('1 / 1'), findsOneWidget);

        // Unrelated rebuilds & stepping through matches NEVER rescan inside build().
        await tester.pumpWidget(
          _wrapApp(
            GrassBagShell(key: shellKey),
            container: container,
          ),
        );
        await tester.pump();
        expect(debugInChatSearchComputeCountOf(shellState), 1);
        expect(debugInChatSearchTurnScanCountOf(shellState), 4);

        // Streaming burst: 15 frames over 150ms (< 250ms throttle) triggers ZERO scans mid-window.
        for (var frame = 1; frame <= 15; frame++) {
          ctrl.state = container.read(appProvider).copyWith(
                isStreaming: true,
                streamTick: frame,
                turns: <NormalizedTurn>[
                  ...baseTurns,
                  NormalizedTurn(
                    turnId: 't-stream',
                    status: 'streaming',
                    userMessage: const NormalizedUserMessage(id: 'u-stream', text: '流式'),
                    assistantText: 'chunk-$frame ${frame == 15 ? 'alpha' : 'text'}',
                  ),
                ],
              );
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(debugInChatSearchComputeCountOf(shellState), 1);

        // Once the 250ms streaming throttle fires, exactly ONE coalesced incremental scan runs,
        // scanning ONLY the 1 modified streaming turn (4 + 1 = 5 total turn scans).
        await tester.pump(const Duration(milliseconds: 140));
        await tester.pump();
        expect(debugInChatSearchComputeCountOf(shellState), 2);
        expect(debugInChatSearchTurnScanCountOf(shellState), 5);
        expect(find.text('1 / 2'), findsOneWidget);

        // Close search -> subsequent streaming frames trigger ZERO scans.
        await tester.tap(find.byTooltip('关闭搜索'));
        await tester.pumpAndSettle();
        for (var frame = 16; frame <= 25; frame++) {
          ctrl.state = container.read(appProvider).copyWith(
                isStreaming: true,
                streamTick: frame,
                turns: <NormalizedTurn>[
                  ...baseTurns,
                  NormalizedTurn(
                    turnId: 't-stream',
                    status: 'streaming',
                    userMessage: const NormalizedUserMessage(id: 'u-stream', text: '流式'),
                    assistantText: 'closed-$frame alpha',
                  ),
                ],
              );
          await tester.pump(const Duration(milliseconds: 30));
        }
        await tester.pump(const Duration(milliseconds: 300));
        expect(debugInChatSearchComputeCountOf(shellState), 2);
      },
    );
  });

  group('R3-B5 Issue #50: Session/Host Switch State Cleanup & JobsPage Guard', () {
    testWidgets(
      'Switching session or host clears _activeTypingCount, stickToBottom, _highlightedTurnId and _highlightClearTimer',
      (tester) async {
        tester.view.physicalSize = const Size(430, 860);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        final hostA = _remoteHost('host-state-a', 'HostA');
        final hostB = _remoteHost('host-state-b', 'HostB');

        ctrl.state = container.read(appProvider).copyWith(
              activeHostId: hostA.id,
              hosts: [container.read(appProvider).localHost, hostA, hostB],
              connectionPhase: ConnectionPhase.disconnected,
              loadingSessions: false,
              activeSessionId: 'sess-a',
              sessions: const [
                ChatSessionItem(id: 'sess-a', title: '会话A', group: '今天'),
                ChatSessionItem(id: 'sess-b', title: '会话B', group: '今天'),
              ],
              turns: const [
                NormalizedTurn(
                  turnId: 'turn-a1',
                  status: 'completed',
                  userMessage: NormalizedUserMessage(id: 'u1', text: '第一轮'),
                  assistantText: '回答一',
                ),
                NormalizedTurn(
                  turnId: 'turn-a2',
                  status: 'completed',
                  userMessage: NormalizedUserMessage(id: 'u2', text: '第二轮'),
                  assistantText: '回答二',
                ),
              ],
            );

        final shellKey = GlobalKey();
        await tester.pumpWidget(
          _wrapApp(
            GrassBagShell(key: shellKey),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        final shellState = shellKey.currentState! as State<GrassBagShell>;

        // Simulate leaked typewriter activity + closed-search highlight timer.
        debugSimulateTypingActiveChanged(shellState, true);
        expect(debugActiveTypingCountOf(shellState), 1);
        expect(debugStickToBottomOf(shellState), isTrue);

        debugJumpToTurnById(shellState, 'turn-a1', highlight: true);
        await tester.pump();
        expect(debugHighlightedTurnIdOf(shellState), 'turn-a1');
        expect(debugHasActiveHighlightTimerOf(shellState), isTrue);

        // Re-arm typing count so both leaks are simultaneously active before session switch.
        debugSimulateTypingActiveChanged(shellState, true);
        expect(debugActiveTypingCountOf(shellState), 2);

        // Switch session on same host -> both _activeTypingCount and highlight timer MUST reset.
        ctrl.state = container.read(appProvider).copyWith(
              activeSessionId: 'sess-b',
              turns: const [
                NormalizedTurn(
                  turnId: 'turn-b1',
                  status: 'completed',
                  userMessage: NormalizedUserMessage(id: 'ub1', text: 'B会话'),
                  assistantText: 'B回答',
                ),
              ],
            );
        await tester.pump();
        expect(debugActiveTypingCountOf(shellState), 0);
        expect(debugStickToBottomOf(shellState), isFalse);
        expect(debugHighlightedTurnIdOf(shellState), isNull);
        expect(debugHasActiveHighlightTimerOf(shellState), isFalse);

        // Re-arm leaks, then switch host -> MUST also clear completely.
        debugJumpToTurnById(shellState, 'turn-b1', highlight: true);
        await tester.pump();
        debugSimulateTypingActiveChanged(shellState, true);
        expect(debugActiveTypingCountOf(shellState), 1);
        expect(debugHighlightedTurnIdOf(shellState), 'turn-b1');
        expect(debugHasActiveHighlightTimerOf(shellState), isTrue);

        ctrl.state = container.read(appProvider).copyWith(
              activeHostId: hostB.id,
              activeSessionId: null,
              turns: const [],
            );
        await tester.pump();
        expect(debugActiveTypingCountOf(shellState), 0);
        expect(debugStickToBottomOf(shellState), isFalse);
        expect(debugHighlightedTurnIdOf(shellState), isNull);
        expect(debugHasActiveHighlightTimerOf(shellState), isFalse);
      },
    );

    testWidgets(
      'openJobsSignal skips splash cover, dismisses focus, prevents duplicate JobsPage pushes, and re-arms after pop',
      (tester) async {
        tester.view.physicalSize = const Size(430, 860);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        final observer = _RouteCountObserver();
        final shellKey = GlobalKey();

        // 1. While isSplashCovered is true, openJobsSignal must NOT push JobsPage.
        await tester.pumpWidget(
          _wrapApp(
            GrassBagShell(key: shellKey, isSplashCovered: true),
            container: container,
            navigatorObservers: [observer],
          ),
        );
        await tester.pumpAndSettle();

        final shellState = shellKey.currentState! as State<GrassBagShell>;
        ctrl.state = container.read(appProvider).copyWith(
              openJobsSignal: container.read(appProvider).openJobsSignal + 1,
            );
        await tester.pumpAndSettle();
        expect(observer.pushedJobsCount, 0);
        expect(find.byType(JobsPage), findsNothing);
        expect(debugJobsRouteOpenOf(shellState), isFalse);

        // 2. Lift splash cover, focus composer, then fire openJobsSignal 3 times rapidly.
        await tester.pumpWidget(
          _wrapApp(
            GrassBagShell(key: shellKey, isSplashCovered: false),
            container: container,
            navigatorObservers: [observer],
          ),
        );
        await tester.pumpAndSettle();

        final composerField = find.byType(TextField);
        final composerFocusNode = tester.widget<TextField>(composerField).focusNode!;
        await tester.tap(composerField);
        await tester.pump();
        expect(composerFocusNode.hasFocus, isTrue);

        for (var i = 0; i < 3; i++) {
          ctrl.state = container.read(appProvider).copyWith(
                openJobsSignal: container.read(appProvider).openJobsSignal + 1,
              );
          await tester.pump(const Duration(milliseconds: 20));
        }
        await tester.pumpAndSettle();

        expect(observer.pushedJobsCount, 1);
        expect(find.byType(JobsPage), findsOneWidget);
        expect(debugJobsRouteOpenOf(shellState), isTrue);
        expect(composerFocusNode.hasFocus, isFalse);

        // 3. Pop JobsPage -> guard resets and allows opening JobsPage again.
        Navigator.of(tester.element(find.byType(JobsPage))).pop();
        await tester.pumpAndSettle();
        expect(find.byType(JobsPage), findsNothing);
        expect(debugJobsRouteOpenOf(shellState), isFalse);

        ctrl.state = container.read(appProvider).copyWith(
              openJobsSignal: container.read(appProvider).openJobsSignal + 1,
            );
        await tester.pumpAndSettle();
        expect(observer.pushedJobsCount, 2);
        expect(find.byType(JobsPage), findsOneWidget);
      },
    );
  });

  group('R3-B5 Issue #50: Composer Token/SessionLabel Leaks & Question Takeover Isolation', () {
    test('GrassBagComposerTextController clearInlineTokens & clearSessionLabels reclaim all entries', () {
      final ctrl = GrassBagComposerTextController();
      addTearDown(ctrl.dispose);

      ctrl.insertInlineToken(const ComposerInlineToken(kind: 'file', path: 'secret/a.env'));
      ctrl.insertInlineToken(const ComposerInlineToken(kind: 'file', path: 'secret/b.env'));
      ctrl.rememberSessionLabel('sess-secret', '私密会话');
      expect(ctrl.debugInlineTokenCount, 2);
      expect(ctrl.debugCodeUnitKeyCount, 2);
      expect(ctrl.debugKnownSessionLabelCount, 1);

      // Delete the second token from text -> retainActiveInText prunes ONLY the removed token.
      ctrl.value = TextEditingValue(
        text: ctrl.text.substring(0, 1),
        selection: const TextSelection.collapsed(offset: 1),
      );
      ctrl.clearInlineTokens(retainActiveInText: true);
      expect(ctrl.debugInlineTokenCount, 1);
      expect(ctrl.debugHasStoredTokenPath('secret/a.env'), isTrue);
      expect(ctrl.debugHasStoredTokenPath('secret/b.env'), isFalse);

      // Full clear wipes remaining tokens & session labels completely.
      ctrl.clearInlineTokens();
      ctrl.clearSessionLabels();
      expect(ctrl.debugInlineTokenCount, 0);
      expect(ctrl.debugCodeUnitKeyCount, 0);
      expect(ctrl.debugKnownSessionLabelCount, 0);
    });

    testWidgets(
      'Exiting Temporary Chat and switching host purge inline tokens, _knownSessionLabels, _plusOpen and _awaitingEditAttachments',
      (tester) async {
        tester.view.physicalSize = const Size(430, 860);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final appCtrl = container.read(appProvider.notifier);
        final hostA = _remoteHost('host-comp-a', 'CompHostA');
        final hostB = _remoteHost('host-comp-b', 'CompHostB');
        appCtrl.state = container.read(appProvider).copyWith(
              activeHostId: hostA.id,
              hosts: [container.read(appProvider).localHost, hostA, hostB],
              connectionPhase: ConnectionPhase.disconnected,
              loadingSessions: false,
            );
        appCtrl.setComposerDraftForScope(hostB.id, null, '查看 @hostB/public.dart');

        final textCtrl = GrassBagComposerTextController();
        final focusNode = FocusNode();
        final plusNotifier = ValueNotifier<bool>(false);
        addTearDown(() {
          textCtrl.dispose();
          focusNode.dispose();
          plusNotifier.dispose();
        });

        final dockKey = GlobalKey();
        await tester.pumpWidget(
          _wrapApp(
            Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: ChatComposerDock(
                  key: dockKey,
                  controller: textCtrl,
                  focusNode: focusNode,
                  plusOpenNotifier: plusNotifier,
                  onOpenTerminal: () {},
                ),
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();
        final dockState = dockKey.currentState! as State<ChatComposerDock>;

        // 1. Enter Temporary Chat, add private file token & session label, open plus & set awaiting flag.
        appCtrl.state = container.read(appProvider).copyWith(
              isTemporaryChat: true,
              activeSessionId: null,
              newChatSignal: container.read(appProvider).newChatSignal + 1,
              sessionRenderGen: container.read(appProvider).sessionRenderGen + 1,
            );
        await tester.pumpAndSettle();

        textCtrl.insertInlineToken(
          const ComposerInlineToken(kind: 'file', path: '/tmp/ephemeral_secret.pem'),
        );
        textCtrl.rememberSessionLabel('temp-sess-1', '临时机密');
        debugSetComposerTransientFlagsForTest(
          dockState,
          plusOpen: true,
          awaitingEditAttachments: true,
        );
        await tester.pump();
        expect(textCtrl.debugHasStoredTokenPath('/tmp/ephemeral_secret.pem'), isTrue);
        expect(textCtrl.debugKnownSessionLabelCount, 1);
        expect(debugComposerPlusOpenOf(dockState), isTrue);
        expect(plusNotifier.value, isTrue);
        expect(debugComposerAwaitingEditAttachmentsOf(dockState), isTrue);

        // Exit Temporary Chat -> private tokens, session labels, _plusOpen and _awaitingEditAttachments MUST reset.
        appCtrl.exitTemporaryChat(silent: true);
        await tester.pumpAndSettle();

        expect(textCtrl.debugInlineTokenCount, 0);
        expect(textCtrl.debugCodeUnitKeyCount, 0);
        expect(textCtrl.debugHasStoredTokenPath('/tmp/ephemeral_secret.pem'), isFalse);
        expect(textCtrl.debugKnownSessionLabelCount, 0);
        expect(debugComposerPlusOpenOf(dockState), isFalse);
        expect(plusNotifier.value, isFalse);
        expect(debugComposerAwaitingEditAttachmentsOf(dockState), isFalse);

        // 2. On Host A, add Host A token & session label, open plus & set awaiting flag, then switch to Host B.
        textCtrl.insertInlineToken(
          const ComposerInlineToken(kind: 'file', path: 'hostA/private_key.dart'),
        );
        textCtrl.rememberSessionLabel('hostA-sess-9', '主机A私密讨论');
        debugSetComposerTransientFlagsForTest(
          dockState,
          plusOpen: true,
          awaitingEditAttachments: true,
        );
        await tester.pump();

        appCtrl.state = container.read(appProvider).copyWith(
              activeHostId: hostB.id,
              activeSessionId: null,
              sessionRenderGen: container.read(appProvider).sessionRenderGen + 1,
            );
        await tester.pumpAndSettle();

        expect(textCtrl.debugHasStoredTokenPath('hostA/private_key.dart'), isFalse);
        expect(textCtrl.debugHasStoredTokenPath('hostB/public.dart'), isTrue);
        expect(textCtrl.debugInlineTokenCount, 1);
        expect(textCtrl.debugKnownSessionLabelCount, 0);
        expect(debugComposerPlusOpenOf(dockState), isFalse);
        expect(plusNotifier.value, isFalse);
        expect(debugComposerAwaitingEditAttachmentsOf(dockState), isFalse);

        // Drain app_state's 1.2s host-context persistence debounce timer.
        await tester.pump(const Duration(seconds: 2));
      },
    );

    testWidgets(
      '_UserQuestionTakeoverCardState resets selections, custom controllers, focus nodes and stashed text when interactionId switches in place',
      (tester) async {
        tester.view.physicalSize = const Size(430, 860);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);

        final cardKey = GlobalKey();

        ActiveUserQuestion buildPrompt(String interactionId, String labelA, String labelB) {
          return ActiveUserQuestion(
            interactionId: interactionId,
            title: '请确认 $interactionId',
            prompt: '问题内容 $interactionId',
            options: [labelA, labelB],
            questions: [
              UserQuestionItem(
                id: 'shared-q-id',
                title: '标题 $interactionId',
                prompt: '问题内容 $interactionId',
                options: [labelA, labelB],
                allowFreeText: true,
              ),
            ],
          );
        }

        // 1. Mount interactionId = 'int-1' with fixed GlobalKey so State is reused on update.
        await tester.pumpWidget(
          _wrapApp(
            Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: buildUserQuestionTakeoverCardForTest(
                  key: cardKey,
                  question: buildPrompt('int-1', '选项甲', '选项乙'),
                  onSubmit: (_) async => true,
                  onCancel: () async => true,
                ),
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        // Enter custom text, then tap option to also populate _selectedById & _stashedCustomById.
        final field1 = find.byType(CupertinoTextField);
        expect(field1, findsOneWidget);
        await tester.tap(field1);
        await tester.pump();
        await tester.enterText(field1, '第一题的私密输入');
        await tester.pump();
        await tester.tap(find.text('选项甲'));
        await tester.pump();

        final snap1 = debugInspectUserQuestionCardState(cardKey.currentState!);
        expect(snap1.selectedById['shared-q-id'], {'选项甲'});
        expect(snap1.stashedCustomById['shared-q-id'], '第一题的私密输入');

        // Enter custom text again so _customCtrls['shared-q-id'].text is also non-empty.
        await tester.enterText(field1, '第一题新输入');
        await tester.pump();
        expect(
          debugInspectUserQuestionCardState(cardKey.currentState!).customTextById['shared-q-id'],
          '第一题新输入',
        );

        // 2. Switch interactionId in-place to 'int-2' (same GlobalKey & same item id 'shared-q-id').
        await tester.pumpWidget(
          _wrapApp(
            Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: buildUserQuestionTakeoverCardForTest(
                  key: cardKey,
                  question: buildPrompt('int-2', '选项甲', '选项丙'),
                  onSubmit: (_) async => true,
                  onCancel: () async => true,
                ),
              ),
            ),
            container: container,
          ),
        );
        // Pump frame so post-frame disposal of old controllers & focus nodes finishes cleanly.
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final snap2 = debugInspectUserQuestionCardState(cardKey.currentState!);
        expect(snap2.selectedById['shared-q-id'] ?? const <String>{}, isEmpty);
        expect(snap2.customTextById['shared-q-id'] ?? '', isEmpty);
        expect(snap2.stashedCustomById, isEmpty);
        expect(snap2.pendingDisposeCtrlCount, 0);
        expect(snap2.pendingDisposeFocusCount, 0);
        expect(snap2.submitting, isFalse);
        expect(tester.widget<CupertinoTextField>(find.byType(CupertinoTextField)).controller?.text, '');

        // 3. Switch interactionId in-place to 'int-3' WITH initialDraft -> new draft hydrates cleanly.
        await tester.pumpWidget(
          _wrapApp(
            Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: buildUserQuestionTakeoverCardForTest(
                  key: cardKey,
                  question: buildPrompt('int-3', '新选项', '另一选项'),
                  initialDraft: (
                    selected: const {'shared-q-id': {'新选项'}},
                    custom: const {'shared-q-id': '新题草稿'},
                  ),
                  onSubmit: (_) async => true,
                  onCancel: () async => true,
                ),
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        final snap3 = debugInspectUserQuestionCardState(cardKey.currentState!);
        expect(snap3.selectedById['shared-q-id'], {'新选项'});
        expect(snap3.customTextById['shared-q-id'], '新题草稿');
        expect(
          tester.widget<CupertinoTextField>(find.byType(CupertinoTextField)).controller?.text,
          '新题草稿',
        );
      },
    );
  });
}
