import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'support/editor_runner.dart';

void main() {
  List<NormalizedTurn> buildTurns(
    int count, {
    bool lastStreaming = false,
    String lastExtra = '',
  }) {
    return [
      for (var i = 0; i < count; i++)
        NormalizedTurn(
          turnId: 'turn-$i',
          status: (i == count - 1 && lastStreaming) ? 'streaming' : 'completed',
          userMessage: NormalizedUserMessage(
            id: 'u-$i',
            text: '用户问题 $i：请帮我分析并给出完整方案。',
          ),
          assistantText: '模型回复 $i：\n'
              '这是第 $i 轮的详细回复内容，用来撑开真实对话消息气泡高度。\n'
              '第二行回复内容，保证多轮对话滚动到底部后的真实布局表现。\n'
              '第三行回复内容，验证键盘弹出时的自动上滑躲避效果。'
              '${i == count - 1 ? lastExtra : ''}',
        ),
    ];
  }

  ScrollPosition findChatScrollPosition(WidgetTester tester) {
    for (final el in find.byType(Scrollable).evaluate()) {
      final st = (el as StatefulElement).state as ScrollableState;
      if (st.position.axis == Axis.vertical) {
        return st.position;
      }
    }
    fail('Expected a vertical chat Scrollable');
  }

  Future<({GrassBagController ctrl, ValueNotifier<double> kb, ValueNotifier<double> height})>
      pumpMobileChatShell(
    WidgetTester tester, {
    Size screenSize = const Size(390, 844),
    bool native = false,
  }) async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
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

    final kbNotifier = ValueNotifier<double>(0.0);
    final heightNotifier = ValueNotifier<double>(screenSize.height);
    addTearDown(kbNotifier.dispose);
    addTearDown(heightNotifier.dispose);

    late GrassBagController appCtrl;

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          appProvider.overrideWith((ref) {
            appCtrl = GrassBagController();
            appCtrl.setGlassTier(GrassBagGlassTier.solid);
            return appCtrl;
          }),
        ],
        child: ListenableBuilder(
          listenable: Listenable.merge([kbNotifier, heightNotifier]),
          builder: (_, __) {
            final kb = kbNotifier.value;
            final h = heightNotifier.value;
            return MediaQuery(
              data: MediaQueryData(
                size: Size(screenSize.width, h),
                padding: EdgeInsets.only(top: 47, bottom: kb > 0 ? 0 : 34),
                viewPadding: const EdgeInsets.only(top: 47, bottom: 34),
                viewInsets: EdgeInsets.only(bottom: kb),
              ),
              child: MaterialApp(
                theme: GrassBagTokens.resolve(
                  GrassBagAccent.teal,
                  Brightness.dark,
                ).toMaterialTheme(),
                home: const GrassBagShell(),
                builder: native ? (_, child) => GbPageRoot(child: child!) : null,
              ),
            );
          },
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 120));
    return (ctrl: appCtrl, kb: kbNotifier, height: heightNotifier);
  }

  Future<void> animateKeyboard(
    WidgetTester tester,
    ValueNotifier<double> kbNotifier,
    List<double> steps,
  ) async {
    for (final h in steps) {
      tester.view.viewInsets = h > 0 ? FakeViewPadding(bottom: h) : FakeViewPadding.zero;
      kbNotifier.value = h;
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pump(const Duration(milliseconds: 120));
  }

  group('Chat keyboard avoidance after model reply', () {
    testWidgets('native multiline growth, interactive IME and history use one bottom inset',
        (tester) async {
      final runner = EditorRunner()..install();
      final env = await pumpMobileChatShell(tester, native: true);
      env.ctrl.state = env.ctrl.state.copyWith(
        activeSessionId: 'editor-test', turns: buildTurns(10, lastExtra: '完成标记'),
        sessionJumpSignal: env.ctrl.state.sessionJumpSignal + 1,
      );
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
      final pos = findChatScrollPosition(tester);
      final input = find.byType(GbComposerEditor);
      final last = find.textContaining('完成标记').last;
      final before = pos.pixels;
      expect(await runner.emit('focus', {'focused': true}), isTrue);
      await tester.pump();
      await animateKeyboard(tester, env.kb, [30, 140, 225, 265, 300, 320]);
      expect(await runner.edit('第一行\n第二行\n第三行'), isTrue);
      expect(await runner.emit('height', {'height': 71.0}), isTrue);
      await tester.pumpAndSettle();
      expect(pos.pixels - before, inInclusiveRange(310, 374));
      expect(tester.getRect(last).bottom, lessThan(tester.getRect(input).top - 8));
      expect(pos.extentAfter, lessThan(2.0));
      // Leave enough history for a 320px inset to shrink without clamping.
      await tester.dragFrom(const Offset(180, 180), const Offset(0, 560));
      await tester.pumpAndSettle();
      final history = pos.pixels;
      expect(pos.extentAfter, greaterThan(420));
      await animateKeyboard(tester, env.kb, [250, 170, 75, 0]);
      await animateKeyboard(tester, env.kb, [45, 130, 250, 320]);
      expect((pos.pixels - history).abs(), lessThan(3));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 20));
    }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      testWidgets(
        'Model finishes streaming reply at bottom -> tapping composer lifts messages 1:1 above keyboard (${platform.name})',
        (tester) async {
          debugDefaultTargetPlatformOverride = platform;
          try {
            final env = await pumpMobileChatShell(tester);
            final appCtrl = env.ctrl;
            final kb = env.kb;

            // 1. Open active streaming session
            appCtrl.state = appCtrl.state.copyWith(
              activeSessionId: 'sess-${platform.name}',
              turns: buildTurns(6, lastStreaming: true, lastExtra: '\n流式输出中…'),
              isStreaming: true,
              sessionJumpSignal: appCtrl.state.sessionJumpSignal + 1,
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));

            // 2. Model streams a large final multi-paragraph burst, then completes
            const finalText = '\n第一段流式回复\n第二段流式回复\n第三段流式回复\n'
                '第四段流式回复\n第五段流式回复\n第六段流式回复\n最终结尾标记';
            appCtrl.state = appCtrl.state.copyWith(
              turns: buildTurns(6, lastStreaming: true, lastExtra: finalText),
              isStreaming: true,
              streamTick: appCtrl.state.streamTick + 1,
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 200));

            appCtrl.state = appCtrl.state.copyWith(
              turns: buildTurns(6, lastStreaming: false, lastExtra: finalText),
              isStreaming: false,
              streamTick: appCtrl.state.streamTick + 1,
            );
            await tester.pump();
            // Pump realistic 60Hz frames so typewriter + 220ms `_ReplyActionStripReveal` + settle finish
            for (var i = 0; i < 45; i++) {
              await tester.pump(const Duration(milliseconds: 33));
            }
            // Wait past the settle window so `stickToBottom` returns to false (idle at bottom)
            await tester.pump(const Duration(milliseconds: 800));
            await tester.pump(const Duration(milliseconds: 200));

            final pos = findChatScrollPosition(tester);
            expect(
              pos.maxScrollExtent - pos.pixels,
              lessThan(2.0),
              reason: 'Post-reply chase must settle at exact bottom on ${platform.name}',
            );

            final pixelsBeforeKb = pos.pixels;
            final lastMsgFinder = find.textContaining('最终结尾标记').last;
            final inputFinder = find.byType(EditableText).first;
            final clearanceBefore =
                tester.getRect(inputFinder).top - tester.getRect(lastMsgFinder).bottom;
            expect(clearanceBefore, greaterThan(20.0));

            // 3. Tap composer and simulate 120Hz smooth keyboard rise 0 -> 320
            await tester.tap(inputFinder);
            await tester.pump();
            await animateKeyboard(
              tester,
              kb,
              [30, 70, 120, 170, 220, 265, 295, 315, 320],
            );

            expect(
              pos.pixels,
              greaterThan(pixelsBeforeKb + 250.0),
              reason: 'Chat must scroll upward when keyboard rises on ${platform.name}',
            );
            final lastMsgBottomOpen = tester.getRect(lastMsgFinder).bottom;
            final inputTopOpen = tester.getRect(inputFinder).top;
            expect(
              lastMsgBottomOpen,
              lessThan(inputTopOpen - 10.0),
              reason: 'Last reply line must remain completely above composer on ${platform.name} '
                  '(lastMsgBottom=$lastMsgBottomOpen, inputTop=$inputTopOpen)',
            );

            // 4. Dismiss keyboard smoothly -> scroll offset returns cleanly
            await animateKeyboard(tester, kb, [260, 180, 100, 35, 0]);
            expect(
              (pos.pixels - pixelsBeforeKb).abs(),
              lessThan(3.0),
              reason: 'Closing keyboard should restore scroll position cleanly on ${platform.name}',
            );
          } finally {
            debugDefaultTargetPlatformOverride = null;
          }
        },
      );
    }

    for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
      testWidgets('Finished turn stays above a reopened IME after final layout growth (${platform.name})', (tester) async {
        debugDefaultTargetPlatformOverride = platform;
        try {
          final env = await pumpMobileChatShell(tester);
          final turns = buildTurns(5);
          env.ctrl.state = env.ctrl.state.copyWith(
            activeSessionId: 'sess-late-layout',
            turns: turns,
            sessionJumpSignal: env.ctrl.state.sessionJumpSignal + 1,
          );
          await tester.pumpAndSettle();
          await tester.pump(const Duration(seconds: 2));
          final pos = findChatScrollPosition(tester);
          final input = find.byType(EditableText).first;
          await tester.tap(input);
          await tester.pump();
          await animateKeyboard(tester, env.kb, [40, 150, 240, 320]);
          await animateKeyboard(tester, env.kb, [180, 40, 0]);
          // An attachment or markdown expansion finishing after the stream
          // settle timer must not leave the final lines under the composer.
          env.ctrl.state = env.ctrl.state.copyWith(
            turns: buildTurns(5, lastExtra: '\nA\nB\nC\nD\nE\nF\n末行标记'),
          );
          await tester.pumpAndSettle();
          await tester.tap(input);
          await tester.pump();
          await animateKeyboard(tester, env.kb, [40, 120, 220, 320]);
          final lastLine = find.textContaining('末行标记').last;
          expect(tester.getRect(lastLine).bottom,
              lessThan(tester.getRect(input).top - 8));
          expect(pos.extentAfter, lessThan(2.0));
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      });
    }

    testWidgets('Return to the beginning resolves the promoted turn id and cancels follow', (tester) async {
      final env = await pumpMobileChatShell(tester);
      final prompt = buildTurns(5, lastStreaming: true, lastExtra: '\n${'回复段落\n' * 52}');
      env.ctrl.state = env.ctrl.state.copyWith(
        activeSessionId: 'sess-turn-promotion',
        turns: prompt,
        isStreaming: true,
        sessionJumpSignal: env.ctrl.state.sessionJumpSignal + 1,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      final done = NormalizedTurn(
        assistantText: prompt.last.assistantText,
        userMessage: prompt.last.userMessage,
        stableKey: prompt.last.stableKey,
        turnId: 'server-promoted',
        status: 'completed',
      );
      env.ctrl.state = env.ctrl.state.copyWith(
        turns: [...prompt.take(4), done],
        isStreaming: false,
        streamTick: env.ctrl.state.streamTick + 1,
      );
      for (var i = 0; i < 45; i++) {
        await tester.pump(const Duration(milliseconds: 33));
      }
      await tester.pumpAndSettle();
      final pos = findChatScrollPosition(tester);
      final atBottom = pos.pixels;
      final action = find.byKey(const ValueKey('reply-scroll-turn-top-server-promoted'));
      expect(action, findsOneWidget);
      await tester.tap(action);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 96));
      // A preceding turn finishes laying out during the jump. A fixed target
      // calculated only at tap time will end below the requested turn.
      env.ctrl.state = env.ctrl.state.copyWith(
        turns: [...buildTurns(4, lastExtra: '\n${'前一条消息补全\n' * 9}'), done],
        streamTick: env.ctrl.state.streamTick + 1,
      );
      await tester.pumpAndSettle();
      expect(atBottom - pos.pixels, greaterThan(280.0));
      final y = tester.getRect(find.textContaining('用户问题 4').last).top;
      expect(y, inInclusiveRange(120, 210));
    });

    testWidgets(
      'Instant OEM single-frame keyboard snap (0 -> 320 -> 0) smoothly lifts messages with zero overlap',
      (tester) async {
        final env = await pumpMobileChatShell(tester);
        env.ctrl.state = env.ctrl.state.copyWith(
          activeSessionId: 'sess-oem-snap',
          turns: buildTurns(8, lastExtra: '\nOEM瞬间弹起结尾标记'),
          isStreaming: false,
          sessionJumpSignal: env.ctrl.state.sessionJumpSignal + 1,
        );
        await tester.pump();
        await tester.pumpAndSettle();

        final pos = findChatScrollPosition(tester);
        final pixelsBefore = pos.pixels;
        final lastMsgFinder = find.textContaining('OEM瞬间弹起结尾标记').last;
        final inputFinder = find.byType(EditableText).first;

        await tester.tap(inputFinder);
        await tester.pump();

        // Instant single-frame jump 0 -> 320 (typical legacy Android OEM IME)
        tester.view.viewInsets = const FakeViewPadding(bottom: 320);
        env.kb.value = 320.0;
        for (var i = 0; i < 24; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        await tester.pumpAndSettle();

        expect(pos.pixels, greaterThan(pixelsBefore + 250.0));
        expect(
          tester.getRect(lastMsgFinder).bottom,
          lessThan(tester.getRect(inputFinder).top - 10.0),
        );

        // Instant single-frame close 320 -> 0
        tester.view.viewInsets = FakeViewPadding.zero;
        env.kb.value = 0.0;
        for (var i = 0; i < 24; i++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        await tester.pumpAndSettle();
        expect((pos.pixels - pixelsBefore).abs(), lessThan(3.0));
      },
    );

    testWidgets(
      'Residual bottom gap (~100px) & slight brush still auto-avoid keyboard; far scroll-up (>400px) never yanks',
      (tester) async {
        final env = await pumpMobileChatShell(tester);
        env.ctrl.state = env.ctrl.state.copyWith(
          activeSessionId: 'sess-gap-and-guard',
          turns: buildTurns(10, lastExtra: '\n近底残余间隙标记'),
          isStreaming: false,
          sessionJumpSignal: env.ctrl.state.sessionJumpSignal + 1,
        );
        await tester.pump();
        await tester.pumpAndSettle();

        final pos = findChatScrollPosition(tester);
        final lastMsgFinder = find.textContaining('近底残余间隙标记').last;
        final inputFinder = find.byType(EditableText).first;

        // 1. Leave a ~100px residual gap near bottom (visually still at bottom; no scroll-to-bottom pill)
        pos.jumpTo(pos.maxScrollExtent - 100.0);
        await tester.pump();
        final nearBottomPixels = pos.pixels;

        await tester.tap(inputFinder);
        await tester.pump();
        await animateKeyboard(
          tester,
          env.kb,
          [40, 100, 180, 260, 320],
        );

        expect(
          pos.pixels,
          greaterThan(nearBottomPixels + 250.0),
          reason: 'Near-bottom residual gap must still lift 1:1 with rising keyboard',
        );
        expect(
          tester.getRect(lastMsgFinder).bottom,
          lessThan(tester.getRect(inputFinder).top),
        );

        // Close keyboard & unfocus
        await animateKeyboard(tester, env.kb, [200, 80, 0]);
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pump();

        // 2. Deliberately scroll FAR UP (>450px) to read older turns -> tapping composer MUST NOT yank!
        await tester.drag(find.byType(CustomScrollView).first, const Offset(0, 520));
        await tester.pumpAndSettle();
        final readingOffset = pos.pixels;
        expect(pos.maxScrollExtent - readingOffset, greaterThan(350.0));

        await tester.tap(inputFinder);
        await tester.pump();
        await animateKeyboard(
          tester,
          env.kb,
          [40, 120, 220, 320],
        );
        expect(
          (pos.pixels - readingOffset).abs(),
          lessThan(4.0),
          reason: 'Opening keyboard while reading old history must NOT yank user to bottom',
        );
      },
    );

    testWidgets(
      'Short conversation (maxScrollExtent == 0 at rest) scrolls up once keyboard reaches reply, across repeated open/close cycles',
      (tester) async {
        final env = await pumpMobileChatShell(tester);
        // 1 turn with moderate reply height (~600px < 844px viewport) -> maxScrollExtent == 0 at rest,
        // but 320px keyboard lifts composer to ~437px which WOULD bury the reply without scrolling!
        env.ctrl.state = env.ctrl.state.copyWith(
          activeSessionId: 'sess-short-chat',
          turns: buildTurns(
            1,
            lastExtra: '\n补充段落一\n补充段落二\n补充段落三\n补充段落四\n补充段落五\n短对话底部标记',
          ),
          isStreaming: false,
          sessionJumpSignal: env.ctrl.state.sessionJumpSignal + 1,
        );
        await tester.pump();
        await tester.pumpAndSettle();

        final pos = findChatScrollPosition(tester);
        expect(pos.maxScrollExtent, lessThan(20.0));
        final lastMsgFinder = find.textContaining('短对话底部标记').last;
        final inputFinder = find.byType(EditableText).first;

        // Cycle 1: open -> verify no overlap -> close
        await tester.tap(inputFinder);
        await tester.pump();
        await animateKeyboard(tester, env.kb, [40, 100, 180, 260, 320]);
        expect(pos.maxScrollExtent, greaterThan(50.0));
        expect(pos.pixels, greaterThan(50.0));
        expect(
          tester.getRect(lastMsgFinder).bottom,
          lessThan(tester.getRect(inputFinder).top - 5.0),
        );

        await animateKeyboard(tester, env.kb, [220, 120, 40, 0]);
        expect(pos.pixels, lessThan(2.0));

        // Cycle 2: reopen keyboard -> verify no stale negative delta poisons second cycle!
        await animateKeyboard(tester, env.kb, [40, 120, 220, 320]);
        expect(pos.pixels, greaterThan(50.0));
        expect(
          tester.getRect(lastMsgFinder).bottom,
          lessThan(tester.getRect(inputFinder).top - 5.0),
        );
      },
    );

    testWidgets(
      'Vertical viewport resize (e.g. split-screen / adjustResize) keeps bottom reply above composer',
      (tester) async {
        final env = await pumpMobileChatShell(tester);
        env.ctrl.state = env.ctrl.state.copyWith(
          activeSessionId: 'sess-viewport-shrink',
          turns: buildTurns(8, lastExtra: '\n视口压缩结尾标记'),
          isStreaming: false,
          sessionJumpSignal: env.ctrl.state.sessionJumpSignal + 1,
        );
        await tester.pump();
        await tester.pumpAndSettle();

        final pos = findChatScrollPosition(tester);
        final pixelsBefore = pos.pixels;
        final lastMsgFinder = find.textContaining('视口压缩结尾标记').last;
        final inputFinder = find.byType(EditableText).first;

        // Shrink viewport height by 280px (simulating adjustResize or split-screen)
        tester.view.physicalSize = const Size(390, 564);
        env.height.value = 564.0;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));

        expect(pos.pixels, greaterThan(pixelsBefore + 250.0));
        expect(
          tester.getRect(lastMsgFinder).bottom,
          lessThan(tester.getRect(inputFinder).top - 5.0),
        );
      },
    );
  });
}
