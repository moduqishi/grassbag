import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Supply a real Load Older action without a remote account.
class _HistoryController extends GrassBagController {
  @override
  Future<void> loadOlderTurns() async {
    state = state.copyWith(
      hasMoreTurns: false,
      turns: [
        for (var i = 0; i < 6; i++)
          NormalizedTurn(
            turnId: 'old$i',
            status: 'completed',
            userMessage: NormalizedUserMessage(id: 'ou$i', text: '老消息 $i'),
            assistantText: '历史回答 $i\n第一段\n第二段\n第三段\n第四段\n第五段',
          ),
        ...state.turns,
      ],
    );
  }
}

void main() {
  // MaterialApp(home: GrassBagShell()) omits the application's actual
  // ScrollBehavior. It used to pass while installed clients lost their anchor.
  for (final scenario in [
    'android',
    'android-temp',
    'ios',
    'ios-temp',
    'android-short',
    'android-snap',
    'android-split',
    'android-resize',
    'android-typing',
    'android-live',
    'android-just-finished',
    'android-reading',
    'android-glass',
    'android-long',
    'android-older',
  ]) {
    testWidgets('App root: $scenario IME attachment stays synchronized with chat', (tester) async {
      final ios = scenario.startsWith('ios');
      final short = scenario.endsWith('short');
      final live = scenario.endsWith('live');
      final justFinished = scenario.endsWith('just-finished');
      final older = scenario.endsWith('older');
      final reading = scenario.endsWith('reading') || older;
      final resize = scenario.endsWith('resize');
      final split = scenario.endsWith('split');
      final typing = scenario.endsWith('typing');
      final temp = scenario.endsWith('temp');
      final snap = scenario.endsWith('snap');
      const ratio = 2.75;
      const w = 396.0, h = 830.0;
      final bottom = ios ? 34.0 : 24.0;
      final previousPlatform = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = ios ? TargetPlatform.iOS : TargetPlatform.android;
      try {
        tester.view.devicePixelRatio = ratio;
        tester.view.physicalSize = const Size(w * ratio, h * ratio);
        tester.view.viewInsets = FakeViewPadding.zero;
        tester.view.viewPadding = FakeViewPadding(top: 36 * ratio, bottom: bottom * ratio);
        tester.view.padding = FakeViewPadding(top: 36 * ratio, bottom: bottom * ratio);
        addTearDown(tester.view.reset);
        GrassBagController.disableAutoAppUpdateCheck = true;
        SharedPreferences.setMockInitialValues({});
        final container = ProviderContainer(overrides: [
          if (older) appProvider.overrideWith((_) => _HistoryController()),
        ]);
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        ctrl.setGlassTier(
            scenario.endsWith('glass') ? GrassBagGlassTier.liquid : GrassBagGlassTier.solid);
        await tester.pumpWidget(UncontrolledProviderScope(
          container: container,
          child: const GrassBagApp(skipLaunchGate: true),
        ));
        await tester.pump(const Duration(milliseconds: 125));
        final lastIndex = short
            ? 0
            : scenario.endsWith('long')
                ? 39
                : 5;
        List<NormalizedTurn> sample(bool stream, {String plus = ''}) => [
              for (var i = 0; i <= lastIndex; i++)
                NormalizedTurn(
                  turnId: 't$i',
                  status: stream && i == lastIndex ? 'streaming' : 'completed',
                  userMessage: NormalizedUserMessage(id: 'u$i', text: '输入 $i'),
                  assistantText:
                      '第 $i 条\n这是回复内容。\n第二行\n第三行\n内容 ${i == lastIndex ? plus : ""}\n末行 $i',
                ),
            ];
        ctrl.state = ctrl.state.copyWith(
          activeSessionId: 'fixture',
          isTemporaryChat: temp,
          hasMoreTurns: older,
          turns: sample(true),
          isStreaming: true,
          sessionJumpSignal: ctrl.state.sessionJumpSignal + 1,
        );
        await tester.pump();
        for (int n = 0; n < 21; n++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        void finish() {
          ctrl.state = ctrl.state.copyWith(
            turns: sample(false, plus: live || justFinished ? '\n新行' * 12 : ''),
            isStreaming: false,
            streamTick: ctrl.state.streamTick + 1,
          );
        }

        if (!live) finish();
        await tester.pump();
        if (!live && !justFinished) {
          for (int n = 0; n < 64; n++) {
            await tester.pump(const Duration(milliseconds: 24));
          }
        }
        final input = find.byType(EditableText).first;
        final pill = find.byKey(const ValueKey('composer-pill'));
        final last = find.textContaining('末行 $lastIndex');
        final list = find.byKey(const ValueKey('active-chat-stage'));
        final scroll = find.descendant(of: list, matching: find.byType(Scrollable)).first;
        // Resolve the live position again after each genuine view metrics update.
        ScrollPosition current() => tester.state<ScrollableState>(scroll).position;
        if (older) {
          current().jumpTo(current().minScrollExtent);
          await tester.pumpAndSettle();
          await tester.tap(find.text('加载更早消息'));
          await tester.pumpAndSettle();
          expect(current().minScrollExtent, lessThan(-450));
          current().jumpTo(-420);
          await tester.pumpAndSettle();
          expect(current().pixels, closeTo(-420, 1));
        } else if (reading) {
          await tester.drag(find.byType(CustomScrollView).first, const Offset(0, 500));
          await tester.pumpAndSettle();
          expect(current().extentAfter, greaterThan(350));
        }
        final initial = current();
        final startPx = initial.pixels;
        double gap() => tester.getRect(pill).top - tester.getRect(last.last).bottom;
        final tracksExactly = !short && !reading && !typing && !live && !justFinished;
        final before = tracksExactly ? gap() : null;
        await tester.tap(input);
        await tester.pump();
        Future<void> step(double kb) async {
          final residual = resize
              ? 0.0
              : split
                  ? kb / 2
                  : kb;
          if (resize || split) {
            tester.view.physicalSize = Size(w * ratio, (h - kb + residual) * ratio);
          }
          tester.view.viewInsets = FakeViewPadding(bottom: residual * ratio);
          tester.view.padding =
              FakeViewPadding(top: 36 * ratio, bottom: kb == 0 ? bottom * ratio : 0);
          if (live && kb == 55) finish();
          if (typing && kb == 135) await tester.enterText(input, '多行\n输入\n内容');
          await tester.pump(const Duration(milliseconds: 12));
          final position = current();
          expect(position, same(initial), reason: 'IME tick $kb must not recreate ScrollPosition');
          expect(tester.getRect(pill).bottom, lessThanOrEqualTo(h - kb + .5));
          if (reading) {
            expect(position.pixels, closeTo(startPx, 1), reason: 'Reading history during $kb');
            return;
          }
          expect(last, findsWidgets, reason: 'Missing latest reply at $kb');
          expect(gap(), greaterThan(8), reason: 'Last reply behind composer at $kb');
          if (before != null) expect(gap(), closeTo(before, 2), reason: 'Out of sync at $kb');
        }

        for (final amount
            in snap ? <double>[350] : <double>[20, 55, 90, 135, 175, 224, 280, 309, 340, 350]) {
          await step(amount);
        }
        for (int n = 0; n < 24; n++) {
          await tester.pump(const Duration(milliseconds: 26));
        }
        if (!reading) expect(current().extentAfter, lessThan(2));
        for (final amount in <double>[200, 70, 0]) {
          await step(amount);
        }
        if (tracksExactly) expect(current().pixels, closeTo(startPx, 2));
        // Already focused: reopening an OEM keyboard need not cause a new focus event.
        for (final amount in <double>[54, 156, 320]) {
          await step(amount);
        }
        if (!reading) expect(current().extentAfter, lessThan(2));
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 10));
      } finally {
        debugDefaultTargetPlatformOverride = previousPlatform;
      }
    });
  }
}
