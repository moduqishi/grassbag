import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MotionHost extends GrassBagController {
  _MotionHost() {
    final host = state.localHost.copyWith(online: true, bridged: true);
    state = state.copyWith(
      onboardingCompleted: true,
      glassTier: GrassBagGlassTier.solid,
      nativeStatusHydrated: true,
      initialDomainsHydrated: true,
      connectionPhase: ConnectionPhase.connected,
      hosts: [host],
      activeSessionId: 'reading-a',
      modelName: 'Synthetic fixture model',
      sessions: const [
        ChatSessionItem(id: 'reading-a', title: '离线长对话', group: '今天')
      ],
      turns: [
        for (var i = 0; i < 16; i++)
          NormalizedTurn(
            turnId: 'chapter-$i',
            status: 'completed',
            userMessage:
                NormalizedUserMessage(id: 'prompt-$i', text: '检查章节 $i'),
            assistantText:
                '第 $i 轮：环境和验收。\n\n${'离线步骤久存，关闭应用后仍然能找到。\n\n' * (i % 3 + 2)}',
          ),
      ],
    );
  }

  @override
  Future<void> probeAndRefreshHost(String id) async {}

  void updateReply(String chunk) {
    final turns = state.turns;
    state = state.copyWith(
      isStreaming: true,
      turns: [
        ...turns.take(turns.length - 1),
        turns.last.copyWith(
          status: 'streaming',
          assistantText: '${turns.last.assistantText}\n$chunk',
        ),
      ],
      streamTick: state.streamTick + 1,
    );
  }
}

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
  });

  for (final reduce in [false, true]) {
    testWidgets(
      'Streaming return chip preserves reading, returns explicitly and releases on the next drag (reduce: $reduce)',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 915);
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            FakeAccessibilityFeatures(disableAnimations: reduce);
        addTearDown(tester.view.reset);
        addTearDown(
            tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
        final ctrl = _MotionHost();
        await tester.pumpWidget(ProviderScope(
          overrides: [appProvider.overrideWith((_) => ctrl)],
          child: const GrassBagApp(skipLaunchGate: true),
        ));
        try {
          await tester.pumpAndSettle();
          final editor = find.byType(EditableText).first;
          const localDraft = '独立的未发送草稿';
          await tester.enterText(editor, localDraft);
          await tester.pumpAndSettle();
          final timeline = find.byType(CustomScrollView).first;
          final scroll =
              tester.widget<CustomScrollView>(timeline).controller!.position;
          await tester.dragFrom(const Offset(210, 270), const Offset(0, 460));
          await tester.pumpAndSettle();
          final before = scroll.pixels;
          expect(scroll.maxScrollExtent - before, greaterThan(200));
          final chip = find.byKey(const ValueKey('scroll-down-droplet'));
          expect(chip, findsOneWidget);
          expect(find.byTooltip('回到底部').hitTestable(), findsOneWidget);
          expect(find.descendant(of: chip, matching: find.text('正在回复')),
              findsNothing);

          ctrl.updateReply('离线回复继续更新。');
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 16));
          expect(tester.takeException(), isNull);
          expect(find.descendant(of: chip, matching: find.text('正在回复')),
              findsOneWidget);
          expect(scroll.pixels, closeTo(before, 2));

          final focusBeforeReturn =
              tester.widget<EditableText>(editor).focusNode.hasFocus;
          final returnButton = find.byTooltip('回到底部查看最新回复');
          for (var i = 0;
              i < 12 && returnButton.hitTestable().evaluate().isEmpty;
              i++) {
            await tester.pump(const Duration(milliseconds: 20));
          }
          await tester.tap(returnButton);
          for (var i = 0; i < 28; i++) {
            await tester.pump(const Duration(milliseconds: 32));
          }
          expect(scroll.extentAfter, lessThan(2));
          expect(chip, findsNothing);
          expect(tester.widget<EditableText>(editor).focusNode.hasFocus,
              focusBeforeReturn);
          expect(
              tester.widget<EditableText>(editor).controller.text, localDraft);

          // Keep a real drag held: incoming growth must not cancel the drag
          // or pull that held reading position back to the live tail.
          final finger = await tester.startGesture(const Offset(215, 345));
          try {
            await finger.moveBy(const Offset(0, 36)); // Win the drag arena.
            await tester.pump(const Duration(milliseconds: 16));
            await finger.moveBy(const Offset(0, 340));
            await tester.pump(const Duration(milliseconds: 32));
            final readingAgain = scroll.pixels;
            expect(scroll.extentAfter, greaterThan(200));
            ctrl.updateReply('补充测试步骤。\n\n' * 10);
            for (var i = 0; i < 8; i++) {
              await tester.pump(const Duration(milliseconds: 24));
            }
            expect(scroll.pixels, closeTo(readingAgain, 2));
            expect(tester.takeException(), isNull);
          } finally {
            await finger.up();
            await tester.pump();
          }
          expect(ctrl.state.activeSessionId, 'reading-a');
          expect(ctrl.state.pendingOutbox, isEmpty);
          expect(
              tester.widget<EditableText>(editor).controller.text, localDraft);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 20));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }

  for (final reduce in [false, true]) {
    testWidgets(
      'Back owns an opening phone sidebar before its first frame (reduced: $reduce)',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 915);
        tester.platformDispatcher.accessibilityFeaturesTestValue =
            FakeAccessibilityFeatures(disableAnimations: reduce);
        addTearDown(tester.view.reset);
        addTearDown(
          tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
        );

        final ctrl = _MotionHost();
        await tester.pumpWidget(
          ProviderScope(
            overrides: [appProvider.overrideWith((_) => ctrl)],
            child: const GrassBagApp(skipLaunchGate: true),
          ),
        );
        final open = find.byKey(const ValueKey('top-left-false'));
        final newChat = find.byKey(const ValueKey('drawer-new-chat-btn'));
        const exit = '再按一次返回退出 GrassBag';
        Future<void> frames() async {
          for (var i = 0; i < 24; i++) {
            await tester.pump(const Duration(milliseconds: 20));
          }
        }

        try {
          await frames();
          final list = find.byType(CustomScrollView).first;
          final pos = tester
              .widget<CustomScrollView>(list)
              .controller!
              .position;
          await tester.dragFrom(const Offset(200, 320), const Offset(0, 450));
          await frames();
          final reading = pos.pixels;
          expect(pos.extentAfter, greaterThan(200));

          await tester.tap(open.hitTestable());
          // The press already requested opening; don't pump an animation
          // frame to make the drawer visible before dispatching Android Back.
          await tester.binding.handlePopRoute();
          await frames();
          expect(ctrl.state.toast?.text, isNot(exit));
          expect(newChat.hitTestable(), findsNothing);
          expect(pos.pixels, closeTo(reading, 1));
          expect(ctrl.state.activeSessionId, 'reading-a');

          // A regular, already painted drawer still handles Back as before.
          await tester.tap(open.hitTestable());
          await frames();
          expect(newChat.hitTestable(), findsOneWidget);
          await tester.binding.handlePopRoute();
          await frames();
          expect(newChat.hitTestable(), findsNothing);
          expect(ctrl.state.toast?.text, isNot(exit));
          expect(pos.pixels, closeTo(reading, 1));

          // Once there is no drawer, the existing exit guard still applies.
          await tester.binding.handlePopRoute();
          await tester.pump();
          expect(ctrl.state.toast?.text, exit);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 20));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }
}
