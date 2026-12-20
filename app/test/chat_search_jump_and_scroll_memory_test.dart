import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart' show GrassBagHaptics;
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _wrapShell(
  ProviderContainer container, {
  Brightness brightness = Brightness.light,
}) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme(),
      builder: (context, inner) => GlassAccessibilityScope(
        child: inner ?? const SizedBox.shrink(),
      ),
      home: const GrassBagShell(),
    ),
  );
}

List<NormalizedTurn> _buildLongTurns(
  String prefix, {
  int count = 6,
  String? needleInTurnIndex1,
}) {
  return [
    for (var i = 0; i < count; i++)
      NormalizedTurn(
        turnId: '$prefix-turn-$i',
        status: 'completed',
        userMessage: NormalizedUserMessage(
          id: '$prefix-u-$i',
          text: '第 ${i + 1} 轮提问：关于架构设计与性能优化的详细问题 $prefix-$i',
        ),
        assistantText: [
          if (i == 1 && needleInTurnIndex1 != null)
            '命中关键段落：$needleInTurnIndex1 需要特别关注并保留上下文。',
          for (var p = 0; p < 8; p++)
            '段落 ${p + 1}：这是第 ${i + 1} 轮的较长回答内容，用于构建真实可滚动的长对话视口高度，确保上滑阅读、搜索跳转与步进定位具备充足的滚动区间。',
        ].join('\n\n'),
      ),
  ];
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagShell.debugStreamClock = DateTime.now;
    GrassBagHaptics.enabled = true;
  });

  tearDown(() {
    GrassBagShell.debugStreamClock = DateTime.now;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  group('UX-1: 跨会话搜索直达与离线本机检索', () {
    test('离线未连宿主时 setSearchQuery 自动检索 _offlineHistoryByHost 正文并生成摘要', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      final hostId = container.read(appProvider).activeHostId;

      final s1 = const ChatSessionItem(
        id: 'sess-redis',
        title: '常规排查记录',
        group: '最近',
      );
      final s2 = const ChatSessionItem(
        id: 'sess-other',
        title: '其他杂项',
        group: '最近',
      );
      ctrl.state = ctrl.state.copyWith(sessions: [s1, s2]);

      ctrl.debugRecordOfflineSessionForTest(hostId, 'sess-redis', [
        const NormalizedTurn(
          turnId: 't-1',
          status: 'completed',
          userMessage: NormalizedUserMessage(id: 'u-1', text: '线上出现超卖问题'),
          assistantText: '建议使用 Redis 分布式锁配合 Lua 脚本保证原子性释放。',
        ),
      ]);
      ctrl.debugRecordOfflineSessionForTest(hostId, 'sess-other', [
        const NormalizedTurn(
          turnId: 't-2',
          status: 'completed',
          userMessage: NormalizedUserMessage(id: 'u-2', text: '帮我写个周报'),
          assistantText: '本周完成了首页性能优化。',
        ),
      ]);

      ctrl.setSearchQuery('分布式锁');
      final st = container.read(appProvider);
      expect(st.searchingSessions, isFalse);
      expect(st.searchSnippets.containsKey('sess-redis'), isTrue);
      expect(st.searchSnippets['sess-redis'], contains('分布式锁'));
      expect(st.searchSnippets.containsKey('sess-other'), isFalse);
      // 标题不含关键词，但正文命中摘要后仍应出现在 filteredSessions 中
      expect(st.filteredSessions.map((e) => e.id).toList(), ['sess-redis']);
    });

    test('selectSession 携带 searchHighlightQuery 并支持 consume 与同会话重点直达', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      final hostId = container.read(appProvider).activeHostId;

      ctrl.state = ctrl.state.copyWith(
        sessions: const [
          ChatSessionItem(id: 'sess-a', title: '对话 A', group: '最近'),
          ChatSessionItem(id: 'sess-b', title: '对话 B', group: '最近'),
        ],
      );
      ctrl.debugRecordOfflineSessionForTest(hostId, 'sess-a', _buildLongTurns('a', count: 3));
      ctrl.debugRecordOfflineSessionForTest(hostId, 'sess-b', _buildLongTurns('b', count: 3));

      ctrl.selectSessionWithSearchHighlight('sess-a', '  液态玻璃  ');
      expect(container.read(appProvider).pendingSearchHighlightQuery, '液态玻璃');
      expect(ctrl.consumePendingSearchHighlightQuery(), '液态玻璃');
      expect(container.read(appProvider).pendingSearchHighlightQuery, isNull);

      // 再次点击当前已激活会话并携带搜索词时，也应设置 pendingSearchHighlightQuery 并递增 sessionJumpSignal
      final prevSignal = container.read(appProvider).sessionJumpSignal;
      ctrl.selectSessionWithSearchHighlight('sess-a', '关键段落');
      expect(container.read(appProvider).pendingSearchHighlightQuery, '关键段落');
      expect(container.read(appProvider).sessionJumpSignal, prevSignal + 1);
    });

    testWidgets('从侧边栏搜索结果切入会话后自动打开会话内搜索并高亮定位命中消息', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(1200, 820);
      addTearDown(tester.view.reset);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      final hostId = container.read(appProvider).activeHostId;

      final turnsA = _buildLongTurns('a', count: 5);
      final turnsB = _buildLongTurns('b', count: 6, needleInTurnIndex1: '量子光学折射');

      ctrl.state = ctrl.state.copyWith(
        tabletSidebarOpen: true,
        sessions: const [
          ChatSessionItem(id: 'sess-a', title: '日常对话 A', group: '最近'),
          ChatSessionItem(id: 'sess-b', title: '渲染引擎讨论 B', group: '最近'),
        ],
      );
      ctrl.debugRecordOfflineSessionForTest(hostId, 'sess-a', turnsA);
      ctrl.debugRecordOfflineSessionForTest(hostId, 'sess-b', turnsB);
      ctrl.selectSession('sess-a');

      await tester.pumpWidget(_wrapShell(container));
      await tester.pumpAndSettle();

      // 在侧边栏搜索离线缓存正文中的关键词
      ctrl.setSearchQuery('量子光学折射');
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('row-sess-b')), findsOneWidget);
      // 模拟用户点击侧边栏搜索结果行
      await tester.tap(find.byKey(const ValueKey('row-sess-b')));
      await tester.pumpAndSettle();

      // 应自动打开会话内搜索栏并填入关键词、展示命中计数
      expect(container.read(appProvider).activeSessionId, 'sess-b');
      expect(container.read(appProvider).pendingSearchHighlightQuery, isNull);
      expect(find.text('1 / 1'), findsOneWidget);
      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(CustomScrollView).last,
          matching: find.byType(Scrollable),
        ),
      );
      // 命中在第 2 轮（靠上），因此不会停在最底部
      expect(
        scrollable.position.maxScrollExtent - scrollable.position.pixels,
        greaterThan(120.0),
      );
    });
  });

  group('UX-2: 多会话阅读位置 LRU 记忆与落地优先级', () {
    test('滚动位置记忆严格遵守 24 条 LRU 上限与访问保活语义', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      for (var i = 0; i < 30; i++) {
        ctrl.saveSessionScrollAnchor('host-1', 's-$i', pixels: 100.0 + i);
      }
      expect(ctrl.savedScrollAnchorCount, 24);
      // 最早的 0..5 应被淘汰，6..29 保留
      expect(ctrl.savedScrollAnchorFor('host-1', 's-0'), isNull);
      expect(ctrl.savedScrollAnchorFor('host-1', 's-5'), isNull);
      expect(ctrl.savedScrollAnchorFor('host-1', 's-6')?.pixels, 106.0);

      // 刚刚访问过 s-6 使其刷新为最新，再插入 1 条时应淘汰 s-7 而保留 s-6
      ctrl.saveSessionScrollAnchor('host-1', 's-30', pixels: 300.0);
      expect(ctrl.savedScrollAnchorCount, 24);
      expect(ctrl.savedScrollAnchorFor('host-1', 's-7'), isNull);
      expect(ctrl.savedScrollAnchorFor('host-1', 's-6')?.pixels, 106.0);
    });

    testWidgets('上滑远离底部后切换会话再切回自动恢复阅读位置；搜索优先于历史位置；未上滑默认回底',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 840));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      final hostId = container.read(appProvider).activeHostId;

      final turnsA = _buildLongTurns('a', count: 8, needleInTurnIndex1: '核心方案锚点');
      final turnsB = _buildLongTurns('b', count: 5);

      ctrl.state = ctrl.state.copyWith(
        sessions: const [
          ChatSessionItem(id: 'sess-a', title: '长对话 A', group: '最近'),
          ChatSessionItem(id: 'sess-b', title: '对话 B', group: '最近'),
        ],
      );
      ctrl.debugRecordOfflineSessionForTest(hostId, 'sess-a', turnsA);
      ctrl.debugRecordOfflineSessionForTest(hostId, 'sess-b', turnsB);
      ctrl.selectSession('sess-a');

      await tester.pumpWidget(_wrapShell(container));
      await tester.pumpAndSettle();

      ScrollPosition chatScrollPos() {
        final scrollable = tester.state<ScrollableState>(
          find.descendant(
            of: find.byType(CustomScrollView).first,
            matching: find.byType(Scrollable),
          ),
        );
        return scrollable.position;
      }

      // 初始落地在底部
      expect(chatScrollPos().maxScrollExtent - chatScrollPos().pixels, lessThan(24.0));

      // 在会话 A 上滑到中部阅读
      await tester.drag(find.byType(CustomScrollView).first, const Offset(0, 1200));
      await tester.pumpAndSettle();
      final savedPixelsA = chatScrollPos().pixels;
      expect(chatScrollPos().maxScrollExtent - savedPixelsA, greaterThan(200.0));

      // 切去会话 B（未上滑，停在底部）
      ctrl.selectSession('sess-b');
      await tester.pumpAndSettle();
      expect(ctrl.savedScrollAnchorFor(hostId, 'sess-a')?.pixels, closeTo(savedPixelsA, 1.0));
      expect(chatScrollPos().maxScrollExtent - chatScrollPos().pixels, lessThan(24.0));

      // 切回会话 A -> 自动恢复上次阅读位置
      ctrl.selectSession('sess-a');
      await tester.pumpAndSettle();
      expect(chatScrollPos().pixels, closeTo(savedPixelsA, 40.0));
      expect(chatScrollPos().maxScrollExtent - chatScrollPos().pixels, greaterThan(150.0));

      // 切去会话 B 后，再带 searchHighlightQuery 切回会话 A -> 搜索优先于历史位置
      ctrl.selectSession('sess-b');
      await tester.pumpAndSettle();
      expect(ctrl.savedScrollAnchorFor(hostId, 'sess-b'), isNull);

      ctrl.selectSessionWithSearchHighlight('sess-a', '核心方案锚点');
      await tester.pumpAndSettle();
      expect(find.text('1 / 1'), findsOneWidget);

      // 切回未上滑过的会话 B -> 默认回底
      ctrl.selectSession('sess-b');
      await tester.pumpAndSettle();
      expect(chatScrollPos().maxScrollExtent - chatScrollPos().pixels, lessThan(24.0));
    });
  });

  group('UX-3: 长对话上一问/下一问步进与长回复完成触觉反馈', () {
    testWidgets('长对话 (>=3 轮) 上滑后出现上一问/下一问悬浮步进条并可平滑步进；短对话不显示',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(430, 840));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      final hostId = container.read(appProvider).activeHostId;

      final shortTurns = _buildLongTurns('short', count: 2);
      final longTurns = _buildLongTurns('long', count: 6);

      ctrl.state = ctrl.state.copyWith(
        sessions: const [
          ChatSessionItem(id: 'sess-short', title: '短对话', group: '最近'),
          ChatSessionItem(id: 'sess-long', title: '长对话', group: '最近'),
        ],
      );
      ctrl.debugRecordOfflineSessionForTest(hostId, 'sess-short', shortTurns);
      ctrl.debugRecordOfflineSessionForTest(hostId, 'sess-long', longTurns);
      ctrl.selectSession('sess-short');

      await tester.pumpWidget(_wrapShell(container));
      await tester.pumpAndSettle();

      // 短对话即使上滑也不显示上一问/下一问悬浮步进条
      await tester.drag(find.byType(CustomScrollView).first, const Offset(0, 600));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('floating-turn-stepper-pill')), findsNothing);

      // 切换到 6 轮长对话，位于底部时不显示
      ctrl.selectSession('sess-long');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('floating-turn-stepper-pill')), findsNothing);

      // 上滑远离底部后，出现轻巧的「上一问 / 下一问」步进胶囊
      await tester.drag(find.byType(CustomScrollView).first, const Offset(0, 1200));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('floating-turn-stepper-pill')), findsOneWidget);
      expect(find.text('上一问'), findsOneWidget);
      expect(find.text('下一问'), findsOneWidget);

      ScrollPosition chatScrollPos() {
        final scrollable = tester.state<ScrollableState>(
          find.descendant(
            of: find.byType(CustomScrollView).first,
            matching: find.byType(Scrollable),
          ),
        );
        return scrollable.position;
      }

      final beforePrev = chatScrollPos().pixels;
      await tester.tap(find.byKey(const ValueKey('floating-turn-stepper-prev')));
      await tester.pumpAndSettle();
      final afterPrev = chatScrollPos().pixels;
      expect(afterPrev, lessThan(beforePrev));

      await tester.tap(find.byKey(const ValueKey('floating-turn-stepper-next')));
      await tester.pumpAndSettle();
      final afterNext = chatScrollPos().pixels;
      expect(afterNext, greaterThan(afterPrev));
    });

    testWidgets('持续 >2 秒的流式回复完成触发 1 次 GrassBagHaptics.confirm()，短回复或切会话不误触发',
        (tester) async {
      final haptics = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'HapticFeedback.vibrate') {
          haptics.add(call.arguments?.toString() ?? 'default');
        }
        return null;
      });

      var now = DateTime(2026, 12, 20, 22, 0, 0);
      GrassBagShell.debugStreamClock = () => now;

      await tester.binding.setSurfaceSize(const Size(430, 840));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      ctrl.state = ctrl.state.copyWith(
        activeSessionId: 'sess-stream',
        sessions: const [
          ChatSessionItem(id: 'sess-stream', title: '流式会话', group: '最近'),
          ChatSessionItem(id: 'sess-idle', title: '空闲会话', group: '最近'),
        ],
        turns: _buildLongTurns('st', count: 2),
        isStreaming: false,
      );

      await tester.pumpWidget(_wrapShell(container));
      await tester.pumpAndSettle();
      haptics.clear();

      // 1) 短流式回复 (1.5s <= 2s)：不触发 lightImpact
      ctrl.state = ctrl.state.copyWith(isStreaming: true);
      await tester.pump();
      now = now.add(const Duration(milliseconds: 1500));
      ctrl.state = ctrl.state.copyWith(isStreaming: false);
      await tester.pump();
      expect(
        haptics.where((e) => e == 'HapticFeedbackType.lightImpact'),
        isEmpty,
      );

      // 2) 长流式回复 (2.6s > 2s)：触发恰好 1 次 lightImpact (GrassBagHaptics.confirm)
      ctrl.state = ctrl.state.copyWith(isStreaming: true);
      await tester.pump();
      now = now.add(const Duration(milliseconds: 2600));
      ctrl.state = ctrl.state.copyWith(isStreaming: false);
      await tester.pump();
      expect(
        haptics.where((e) => e == 'HapticFeedbackType.lightImpact'),
        hasLength(1),
      );

      // 3) 长流式进行中切换到空闲会话：不应误触发完成触觉
      haptics.clear();
      ctrl.state = ctrl.state.copyWith(isStreaming: true);
      await tester.pump();
      now = now.add(const Duration(seconds: 5));
      ctrl.state = ctrl.state.copyWith(
        activeSessionId: 'sess-idle',
        isStreaming: false,
      );
      await tester.pump();
      expect(
        haptics.where((e) => e == 'HapticFeedbackType.lightImpact'),
        isEmpty,
      );
    });
  });
}
