import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/chat_message_viewport.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Supply a real Load Older action without a remote account.
class _HistoryController extends GrassBagController {
  int requests = 0;
  Completer<bool>? pending;

  @override
  Future<void> loadOlderTurns() async {
    requests++;
    final scope = state.chatScope;
    state = state.copyWith(loadingOlderTurns: true);
    final succeeds = await (pending?.future ?? Future.value(true));
    if (state.chatScope != scope) return;
    if (!succeeds) {
      state = state.copyWith(loadingOlderTurns: false);
      return;
    }
    state = state.copyWith(
      loadingOlderTurns: false,
      hasMoreTurns: false,
      clearTurnsNextCursor: true,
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
  testWidgets('history failures retry explicitly; offline and switched sessions do not fetch the wrong page',
      (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(tester.view.reset);
    GrassBagController.disableAutoAppUpdateCheck = true;
    addTearDown(() => GrassBagController.disableAutoAppUpdateCheck = false);
    SharedPreferences.setMockInitialValues({});
    final ctrl = _HistoryController();
    final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
    addTearDown(container.dispose);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: const GrassBagApp(skipLaunchGate: true),
    ));
    await tester.pump(const Duration(milliseconds: 160));
    List<NormalizedTurn> sample(String prefix) => [
      for (var i = 0; i < 7; i++)
        NormalizedTurn(
          turnId: '$prefix-$i',
          status: 'completed',
          userMessage: NormalizedUserMessage(id: 'u-$prefix-$i', text: '$prefix $i'),
          assistantText: '内容 $i\n' * 6,
        ),
    ];
    ctrl.state = ctrl.state.copyWith(
      activeSessionId: 'offline-list',
      connectionPhase: ConnectionPhase.reconnecting,
      hasMoreTurns: true,
      turnsNextCursor: 'before-first',
      turns: sample('首对话'),
    );
    await tester.pumpAndSettle();
    final view = find.descendant(
      of: find.byKey(const ValueKey('active-chat-stage')),
      matching: find.byType(Scrollable),
    ).first;
    Future<void> moveToOldEdge() async {
      final p = tester.state<ScrollableState>(view).position;
      p.jumpTo(p.minScrollExtent);
      await tester.pump(const Duration(milliseconds: 32));
      await tester.drag(view, const Offset(0, 130));
      await tester.pump(const Duration(milliseconds: 48));
    }

    await moveToOldEdge();
    expect(ctrl.requests, 0);
    ctrl.state = ctrl.state.copyWith(
      connectionPhase: ConnectionPhase.connected,
      hosts: [
        for (final h in ctrl.state.hosts)
          if (h.id == ctrl.state.activeHostId) h.copyWith(online: true, bridged: true) else h,
      ],
    );
    await tester.pumpAndSettle();
    final error = Completer<bool>();
    ctrl.pending = error;
    await moveToOldEdge();
    expect(ctrl.requests, 1);
    error.complete(false);
    await tester.pumpAndSettle();
    final retry = find.text('重试加载更早消息');
    expect(retry, findsOneWidget);
    await moveToOldEdge();
    expect(ctrl.requests, 1, reason: 'failure must not create an automatic retry loop');

    final late = Completer<bool>();
    ctrl.pending = late;
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pump();
    expect(ctrl.requests, 2);
    ctrl.state = ctrl.state.copyWith(
      activeSessionId: 'next-chat',
      sessionRenderGen: ctrl.state.sessionRenderGen + 1,
      clearTurnsNextCursor: true,
      hasMoreTurns: false,
      loadingOlderTurns: false,
      turns: sample('下个对话'),
    );
    late.complete(true);
    await tester.pumpAndSettle();
    expect(ctrl.state.turns.map((t) => t.turnId), everyElement(startsWith('下个对话')));
    expect(retry, findsNothing);
    await moveToOldEdge();
    expect(ctrl.requests, 2, reason: 'no history cursor means no request');
  });

  for (final empty in [false, true]) {
    testWidgets('Reading window protects the ${empty ? 'temporary start' : 'reconnecting turn'}',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 695);
      tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 26);
      tester.view.padding = const FakeViewPadding(top: 44, bottom: 26);
      addTearDown(tester.view.reset);
      GrassBagController.disableAutoAppUpdateCheck = true;
      SharedPreferences.setMockInitialValues({});
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const GrassBagApp(skipLaunchGate: true),
      ));
      await tester.pump(const Duration(seconds: 1));
      if (empty) {
        ctrl.startTemporaryChat(announce: false);
      } else {
        ctrl.state = ctrl.state.copyWith(
          activeSessionId: 'example',
          sessionJumpSignal: ctrl.state.sessionJumpSignal + 1,
          connectionPhase: ConnectionPhase.reconnecting,
          turns: [
            for (var i = 0; i < 9; i++)
              NormalizedTurn(
                turnId: 't$i',
                status: 'completed',
                userMessage: NormalizedUserMessage(id: 'u$i', text: '输入 $i'),
                assistantText: '第 $i 条输出，一段很长的说明。\n' * 30,
              ),
          ],
        );
      }
      Future<void> settle() async {
        for (int i = 0; i < 26; i++) {
          await tester.pump(const Duration(milliseconds: 24));
        }
      }

      await settle();
      final window = find.byKey(const ValueKey('chat-reading-window'));
      final pill = find.byKey(const ValueKey('composer-pill'));
      final reconnect = find.byKey(const ValueKey('top-reconnecting-recovery-pill'));
      final action = find.byKey(const ValueKey('top-reconnecting-now-btn'));
      expect(window, findsOneWidget);
      expect(
        find.descendant(of: window, matching: find.byKey(
          ValueKey(empty ? 'empty-chat-stage' : 'active-chat-stage'),
        )),
        findsOneWidget,
      );
      if (!empty) {
        expect(reconnect, findsOneWidget);
        expect(find.textContaining('连接中断 ·'), findsOneWidget);
        expect(tester.getSize(action).height, greaterThanOrEqualTo(48));
      }
      final render = tester.renderObject<RenderClipRect>(window);
      final fullViewport = render.size;
      for (final kb in [0.0, 110.0, 264.0, 0.0]) {
        tester.view.viewInsets = FakeViewPadding(bottom: kb);
        tester.view.padding = FakeViewPadding(top: 44, bottom: kb == 0 ? 26 : 0);
        await settle();
        expect(tester.renderObject(window), same(render));
        expect(render.size, fullViewport);
        expect(render.clipBehavior, Clip.hardEdge);
        final visible = render.clipper!.getClip(render.size).shift(render.localToGlobal(Offset.zero));
        expect(visible.height, greaterThan(0));
        expect(visible.top, greaterThanOrEqualTo(empty ? 100 : tester.getRect(reconnect).bottom));
        expect(visible.bottom, lessThanOrEqualTo(tester.getRect(pill).top + 1));
        expect(render.clipper!.getApproximateClipRect(render.size),
            render.clipper!.getClip(render.size));
      }
      if (!empty) {
        final jump = find.byKey(const ValueKey('reply-scroll-turn-top-t8'));
        final more = find.byTooltip('更多操作').last;
        expect(jump, findsOneWidget);
        expect(tester.getCenter(jump).dy, closeTo(tester.getCenter(more).dy, 1));
        await tester.tap(more);
        await settle();
        expect(find.text('分叉对话'), findsOneWidget);
        await tester.binding.handlePopRoute();
        await settle();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 10));
    });
  }

  // MaterialApp(home: GrassBagShell()) omits the application's actual
  // ScrollBehavior. It used to pass while installed clients lost their anchor.
  for (final scenario in [
    'android',
    'android-temp',
    'ios',
    'ios-temp',
    'ios-glass',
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
          turnsNextCursor: older ? 'before-fixture-old-page' : null,
          connectionPhase: older ? ConnectionPhase.connected : null,
          hosts: older ? [
            for (final host in ctrl.state.hosts)
              if (host.id == ctrl.state.activeHostId) host.copyWith(online: true, bridged: true) else host,
          ] : null,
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
          expect((ctrl as _HistoryController).requests, 0, reason: 'programmatic jumps do not fetch history');
          expect(find.text('加载更早消息'), findsNothing);
          final first = find.text('输入 0');
          final readingY = tester.getTopLeft(first).dy;
          final pending = Completer<bool>();
          ctrl.pending = pending;
          final viewport = find.byType(CustomScrollView).first;
          for (var i = 0; i < 2; i++) {
            await tester.drag(viewport, const Offset(0, 140));
            await tester.pump(const Duration(milliseconds: 48));
          }
          expect(ctrl.requests, 1);
          pending.complete(true);
          await tester.pumpAndSettle();
          expect(tester.getTopLeft(first).dy, closeTo(readingY, 1.0));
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
        final veil = find.byType(GrassBagCanvasStatusDissolve);
        final usesStatusDissolve = !ios && scenario.endsWith('glass');
        expect(veil, usesStatusDissolve ? findsOneWidget : findsNothing);
        if (usesStatusDissolve) {
          expect(tester.getRect(veil).top, 0);
          expect(tester.getSize(veil), const Size(w, 36 + 52));
        }
        final viewport = tester.renderObject<RenderClipRect>(
          find.byKey(const ValueKey('chat-reading-window')),
        );
        ChatViewportBounds bounds() => viewport.clipper! as ChatViewportBounds;
        final fullBleed = !ios && scenario.endsWith('glass');
        expect(bounds().immersive, fullBleed);
        if (fullBleed) {
          expect(bounds().paintBounds(viewport.size), Offset.zero & viewport.size);
          expect(bounds().getClip(viewport.size).top, greaterThan(0));
          expect(bounds().getClip(viewport.size).bottom, lessThan(viewport.size.height));
        }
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
          final paint = bounds().paintBounds(viewport.size);
          final readingClip = bounds().getClip(viewport.size);
          if (fullBleed) {
            final inset = bounds().physicalKeyboardInset?.value ?? bounds().fallbackInset;
            expect(inset, closeTo(residual, .01));
            expect(paint.top, 0);
            expect(paint.bottom, closeTo(viewport.size.height - inset, .01));
            expect(paint.bottom, greaterThan(readingClip.bottom));
          } else {
            expect(paint, readingClip);
          }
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
