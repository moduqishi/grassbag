import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/main.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _turnQueue = <QueuedMessageItem>[
  QueuedMessageItem(id: 'a', text: '第一条待发', mode: 'queue'),
  QueuedMessageItem(id: 'b', text: '第二条待发', mode: 'queue'),
  QueuedMessageItem(id: 'c', text: '第三条待发', mode: 'queue'),
];

class _Controller extends GrassBagController {
  final actions = <String>[];

  void setFixture({required bool temporary, bool withPriority = true, int count = 3, String slot = 'session-a'}) {
    state = state.copyWith(
      onboardingCompleted: true,
      activeSessionId: slot,
      isTemporaryChat: temporary,
      glassTier: GrassBagGlassTier.solid,
      connectionPhase: ConnectionPhase.connected,
      initialDomainsHydrated: true,
      nativeStatusHydrated: true,
      isStreaming: true,
      loadingSession: false,
      modelName: 'Synthetic Model',
      hosts: [state.localHost.copyWith(online: true, bridged: true)],
      sessions: temporary ? const [] : [ChatSessionItem(id: slot, title: '离线示例', group: '今天', running: true)],
      liveCapabilities: Capabilities.fromJson({
        'v': 1,
        'domains': {'chat': {'ok': true, 'features': ['queue', 'steer', if (withPriority) 'queue-next-v1']}},
      }),
      turns: const [
        NormalizedTurn(
          turnId: 'sample-turn', status: 'streaming',
          userMessage: NormalizedUserMessage(id: 'sample-input', text: '演示进入生成中'),
          assistantText: '正在处理离线占位任务。',
        ),
      ],
      queuedMessages: _turnQueue.take(count).toList(),
    );
  }

  void reorderFixture(List<QueuedMessageItem> items) {
    state = state.copyWith(queuedMessages: items);
  }

  @override
  bool get canMoveQueuedTurn => state.liveCapabilities?.hasFeature('chat', 'queue-next-v1') == true;

  @override
  Future<void> probeAndRefreshHost(String id) async {}

  @override
  Future<bool> recallQueuedMessage(String id) async {
    actions.add('recall:$id'); return false;
  }

  @override
  Future<bool> moveQueuedTurnFirst(String id, {required List<String> expected}) async {
    actions.add('priority:$id:${expected.join(',')}'); return false;
  }

  @override
  Future<bool> promoteQueuedMessage(String id) async {
    actions.add('steer:$id'); return false;
  }

  @override
  Future<bool> sendQueuedMessageNow(String id) async {
    actions.add('interrupt:$id'); return false;
  }
}

Finder k(String key) => find.byKey(ValueKey(key));

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
  });

  for (final isTemp in [false, true]) {
    testWidgets('Pinned strip local browsing, direct row controls and scope in ${isTemp ? 'Temporary' : 'ordinary'} GrassBagApp', (tester) async {
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(412, 915);
      addTearDown(tester.view.reset);
      final ctrl = _Controller()..setFixture(temporary: isTemp, slot: isTemp ? 'temp:preview' : 'session-a');
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(ProviderScope(
        overrides: [appProvider.overrideWith((_) => ctrl)],
        child: const GrassBagApp(skipLaunchGate: true),
      ));
      await tester.pumpAndSettle();
      final edit = find.byType(EditableText).first;
      const draft = 'unsubmitted local synthetic 284 file';
      try {
        await tester.enterText(edit, draft);
        tester.view.viewInsets = const FakeViewPadding(bottom: 310);
        await tester.pumpAndSettle();
        final deck = k('composer-queue-deck');
        final pill = k('composer-pill');
        expect(tester.getRect(deck).bottom, lessThanOrEqualTo(tester.getRect(pill).top));
        expect(tester.getRect(pill).bottom, lessThanOrEqualTo(605));
        final selection = k('queue-preview-selected');
        final gesture = k('queue-preview-vertical');
        final initialGestureRect = tester.getRect(gesture);
        expect(tester.widget<Text>(selection).data, '第一条待发');
        expect(tester.getSize(k('queue-preview-cycle')).shortestSide, greaterThanOrEqualTo(48));
        expect(tester.getSize(k('queue-open-all')).shortestSide, greaterThanOrEqualTo(48));
        final actions = tester.getSemantics(k('queue-collapse-toggle')).getSemanticsData().customSemanticsActionIds;
        expect(actions, hasLength(2));
        final ids = actions!;
        final next = ids.firstWhere((i) => CustomSemanticsAction.getAction(i)?.label == '查看下一条待发消息');
        // A screen reader and a local drag do the same read-only operation.
        tester.binding.performSemanticsAction(SemanticsActionEvent(
          viewId: tester.view.viewId,
          nodeId: tester.getSemantics(k('queue-collapse-toggle')).id,
          type: SemanticsAction.customAction,
          arguments: next,
        ));
        await tester.pump();
        expect(tester.widget<Text>(selection).data, '第二条待发');
        await tester.drag(gesture, const Offset(0, -27));
        await tester.pumpAndSettle();
        expect(tester.widget<Text>(selection).data, '第三条待发');
        await tester.drag(gesture, const Offset(0, 27));
        await tester.pumpAndSettle();
        expect(tester.widget<Text>(selection).data, '第二条待发');
        expect(tester.getRect(gesture), initialGestureRect);
        expect(tester.widget<EditableText>(edit).focusNode.hasFocus, isTrue);
        expect(tester.widget<EditableText>(edit).controller.text, draft);
        expect(ctrl.state.queuedMessages.map((q) => q.id), ['a', 'b', 'c']);
        expect(ctrl.actions, isEmpty);
        expect(k('queue-details'), findsNothing, reason: 'swipe does not open list');

        await tester.tap(k('queue-open-all'));
        await tester.pumpAndSettle();
        final panel = k('queue-details');
        final compactHeader = k('compact-sheet-header');
        expect(panel, findsOneWidget);
        expect(compactHeader, findsOneWidget);
        expect(tester.getSize(compactHeader).height, lessThanOrEqualTo(50));
        expect(tester.getRect(panel).top - tester.getRect(compactHeader).bottom,
            inInclusiveRange(0.0, 2.0));
        expect(tester.getSize(panel).height, lessThanOrEqualTo(300));
        final rowActions = {
          'queue-promote-b': '将第 2 条改为插话，当前步骤后加入本轮',
          'queue-next-b': '第 2 条下轮优先，不打断当前回复',
          'queue-recall-b': '撤回第 2 条到输入框',
        };
        for (final entry in rowActions.entries) {
          expect(tester.getSize(k(entry.key)).shortestSide, greaterThanOrEqualTo(48));
          expect(find.bySemanticsLabel(entry.value), findsOneWidget);
        }
        await tester.tap(k('queue-next-b'));
        await tester.pump();
        await tester.tap(k('queue-promote-b'));
        await tester.pump();
        await tester.tap(k('queue-recall-b'));
        await tester.pump();
        expect(ctrl.actions, ['priority:b:a,b,c', 'steer:b', 'recall:b']);
        expect(ctrl.state.queuedMessages.map((q) => q.id), ['a', 'b', 'c']);
        expect(ctrl.state.isTemporaryChat, isTemp);

        // Same visible IDs in another scope do not retain either dropdown or selection.
        ctrl.setFixture(temporary: isTemp, count: 1, withPriority: false, slot: 'new-scope');
        // Let the guarded sheet close and its modal barrier finish exiting.
        await tester.pumpAndSettle();
        expect(k('queue-details'), findsNothing);
        expect(k('queue-preview-cycle'), findsNothing);
        expect(tester.widget<Text>(selection).data, '第一条待发');
        expect(k('queue-recall-next').hitTestable(), findsOneWidget);
        await tester.tap(k('queue-recall-next'));
        await tester.pump();
        expect(ctrl.actions.last, 'recall:a');
        if (isTemp) {
          await tester.pump(const Duration(seconds: 2));
          final pref = await SharedPreferences.getInstance();
          expect(pref.getKeys().any((name) => pref.get(name).toString().contains(draft)), isFalse);
        }
      } finally {
        semantics.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 12));
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }

  for (final reduce in [false, true]) {
    testWidgets(
      'Card track follows, snaps back, and never mutates the inbox (reduceMotion: $reduce)',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 915);
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            FakeAccessibilityFeatures(disableAnimations: reduce);
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
        final ctrl = _Controller()..setFixture(temporary: true, slot: 'temp:motion');
        await tester.pumpWidget(ProviderScope(
          overrides: [appProvider.overrideWith((_) => ctrl)],
          child: const GrassBagApp(skipLaunchGate: true),
        ));
        await tester.pumpAndSettle();
        final edit = find.byType(EditableText).first;
        final surface = k('queue-preview-vertical');
        final active = k('queue-preview-selected');
        final fading = k('queue-preview-slide-from');
        final entering = k('queue-preview-slide-to');
        String? visibleText() => tester.widget<Text>(active).data;

        try {
          await tester.enterText(edit, '仅内存草稿');
          tester.view.viewInsets = const FakeViewPadding(bottom: 310);
          await tester.pumpAndSettle();
          final before = tester.getRect(surface);
          final pill = tester.getRect(k('composer-pill'));
          final interrupted = await tester.startGesture(before.center);
          await interrupted.moveBy(const Offset(0, -28));
          await tester.pump();
          expect(visibleText(), '第一条待发', reason: 'Holding never advances selection');
          expect(tester.getRect(surface), before);
          expect(tester.getRect(k('composer-pill')), pill);
          expect(entering, reduce ? findsNothing : findsOneWidget);
          if (!reduce) {
            expect(tester.widget<FractionalTranslation>(fading).translation.dy,
                inExclusiveRange(-1.0, 0.0));
            expect(tester.widget<FractionalTranslation>(entering).translation.dy,
                inExclusiveRange(0.0, 1.0));
            final oldGlass = find.descendant(of: fading, matching: find.byType(GrassBagGlass));
            final newGlass = find.descendant(of: entering, matching: find.byType(GrassBagGlass));
            expect(oldGlass, findsOneWidget);
            expect(newGlass, findsOneWidget);
            final oldRect = tester.getRect(oldGlass);
            final newRect = tester.getRect(newGlass);
            expect(oldRect.top, lessThan(before.top));
            expect(newRect.top, greaterThan(before.top));
            expect(oldRect.bottom, lessThanOrEqualTo(newRect.top),
                reason: 'No pixel is covered by both moving lens faces');
            expect(tester.widget<GrassBagGlass>(newGlass).borderRadius, 19);
            expect(k('queue-open-all').hitTestable(), findsNothing,
                reason: 'Transient moving cards cannot fire a control');
          }
          await interrupted.cancel();
          await tester.pump();
          await tester.pumpAndSettle();
          expect(entering, findsNothing);
          expect(k('queue-open-all').hitTestable(), findsOneWidget);
          expect(visibleText(), '第一条待发');
          expect(ctrl.actions, isEmpty);
          expect(ctrl.state.queuedMessages.map((q) => q.id), ['a', 'b', 'c']);

          final reversing = await tester.startGesture(before.center);
          await reversing.moveBy(const Offset(0, -27));
          await tester.pump();
          await reversing.moveBy(const Offset(0, 53));
          await tester.pump();
          if (!reduce) {
            expect(tester.widget<FractionalTranslation>(fading).translation.dy,
                inExclusiveRange(0.0, 1.0));
          }
          await reversing.up();
          await tester.pumpAndSettle();
          expect(visibleText(), '第三条待发');
          expect(entering, findsNothing);
          expect(tester.getRect(surface), before);

          final reordered = await tester.startGesture(before.center);
          await reordered.moveBy(const Offset(0, -32));
          await tester.pump();
          ctrl.reorderFixture([_turnQueue[2], _turnQueue[0], _turnQueue[1]]);
          await tester.pump();
          expect(entering, findsNothing);
          await reordered.up();
          await tester.pumpAndSettle();
          expect(visibleText(), '第三条待发', reason: 'The old swipe cannot browse a new order');
          expect(ctrl.state.queuedMessages.map((q) => q.id), ['c', 'a', 'b']);

          final changed = await tester.startGesture(before.center);
          await changed.moveBy(const Offset(0, -37));
          await tester.pump();
          // An authoritative host update while the finger is down resets the
          // visual deck. Releasing that old gesture must not select new rows.
          ctrl.setFixture(temporary: true, count: 1, slot: 'temp:motion');
          await tester.pump();
          expect(surface, findsNothing);
          expect(entering, findsNothing);
          expect(visibleText(), '第一条待发');
          await changed.up();
          await tester.pumpAndSettle();
          expect(visibleText(), '第一条待发');
          expect(ctrl.actions, isEmpty);
          expect(ctrl.state.queuedMessages.map((q) => q.id), ['a']);
          expect(tester.widget<EditableText>(edit).controller.text, '仅内存草稿');
          expect(tester.widget<EditableText>(edit).focusNode.hasFocus, isTrue);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 12));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }

  testWidgets('Compact details at 320dp with large fonts and a soft keyboard, no phantom next action', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 844);
    tester.platformDispatcher.textScaleFactorTestValue = 1.8;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final ctrl = _Controller()..setFixture(temporary: false, withPriority: false);
    await tester.pumpWidget(ProviderScope(
      overrides: [appProvider.overrideWith((_) => ctrl)],
      child: const GrassBagApp(skipLaunchGate: true),
    ));
    await tester.pumpAndSettle();
    try {
      await tester.enterText(find.byType(EditableText).first, '未发送的合成草稿');
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
      await tester.tap(k('queue-open-all'));
      await tester.pumpAndSettle();
      expect(k('compact-sheet-header').hitTestable(), findsOneWidget);
      expect(k('queue-next-b'), findsNothing);
      expect(k('queue-next-c'), findsNothing);
      final recall = k('queue-recall-b');
      await tester.ensureVisible(recall);
      expect(tester.getSize(recall).shortestSide, greaterThanOrEqualTo(48));
      expect(recall.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(ctrl.actions, isEmpty);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(k('queue-details'), findsNothing);
      expect(tester.widget<EditableText>(find.byType(EditableText).first).controller.text,
          '未发送的合成草稿');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 12));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

}
