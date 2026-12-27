import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _RapidSidebarHost extends GrassBagController {
  _RapidSidebarHost({GrassBagGlassTier glassTier = GrassBagGlassTier.liquid}) {
    final host = state.localHost.copyWith(online: true, bridged: true);
    state = state.copyWith(
      onboardingCompleted: true,
      glassTier: glassTier,
      nativeStatusHydrated: true,
      initialDomainsHydrated: true,
      connectionPhase: ConnectionPhase.connected,
      hosts: [host],
      activeSessionId: 'rapid-s1',
      modelName: 'Synthetic rapid sidebar model',
      sessions: const [
        ChatSessionItem(id: 'rapid-s1', title: '快速开合测试对话', group: '今天'),
        ChatSessionItem(id: 'rapid-s2', title: '备用对话', group: '今天'),
      ],
      turns: const [
        NormalizedTurn(
          turnId: 'rapid-t1',
          status: 'completed',
          userMessage: NormalizedUserMessage(id: 'u1', text: '测试侧边栏快速开合'),
          assistantText: '收到，主界面控件在收起侧边栏后应立即可交互。',
        ),
      ],
    );
  }

  @override
  Future<void> probeAndRefreshHost(String id) async {}
}

const _phoneDrawerBtn = ValueKey('top-left-false');
const _tabletDrawerBtn = ValueKey('top-left-true');
const _drawerScrim = ValueKey('phone-drawer-scrim');
const _drawerNewChatBtn = ValueKey('drawer-new-chat-btn');

Finder _composerEditable() => find.descendant(
      of: find.byType(ChatComposerDock),
      matching: find.byType(EditableText),
    );

/// Advances [totalMs] using fixed [stepMs] frames (e.g. 8ms for 120Hz, 16ms for 60Hz)
/// to mirror real high-refresh mobile vsync ticks instead of a single coarse jump.
Future<void> _pumpFrames(
  WidgetTester tester, {
  required int totalMs,
  int stepMs = 8,
}) async {
  var elapsed = 0;
  while (elapsed < totalMs) {
    final delta = (totalMs - elapsed) < stepMs ? (totalMs - elapsed) : stepMs;
    await tester.pump(Duration(milliseconds: delta));
    elapsed += delta;
  }
}

/// Verifies the phone drawer has cleanly converged with zero residual scrim and
/// that every primary chat control responds immediately to real hit-tested taps.
Future<void> _assertPhoneMainUiInteractive(
  WidgetTester tester, {
  required int stepMs,
  required String probeText,
}) async {
  // Closing spring must converge deterministically within 560ms (never hang or stall).
  await _pumpFrames(tester, totalMs: 560, stepMs: stepMs);

  expect(find.byKey(_drawerScrim), findsNothing);
  expect(find.byKey(_drawerNewChatBtn).hitTestable(), findsNothing);
  expect(find.byKey(_phoneDrawerBtn).hitTestable(), findsOneWidget);

  // Tap composer directly (strict hit-test) and type to confirm zero invisible blocker.
  final composer = _composerEditable();
  expect(composer.hitTestable(), findsOneWidget);
  await tester.tap(composer.hitTestable());
  await _pumpFrames(tester, totalMs: 32, stepMs: stepMs);
  expect(tester.widget<EditableText>(composer).focusNode.hasFocus, isTrue);

  await tester.enterText(composer, probeText);
  await tester.pump();
  expect(tester.widget<EditableText>(composer).controller.text, probeText);
}

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('Item #355: rapid sidebar open + immediate close never freezes app', () {
    for (final stepMs in [8, 16]) {
      for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.solid]) {
        testWidgets(
          'Phone open then immediate scrim/back/double-tap close across 0..500ms windows '
          '(${stepMs == 8 ? "120Hz" : "60Hz"}, tier: ${tier.name})',
          (tester) async {
            tester.view.devicePixelRatio = 1;
            tester.view.physicalSize = const Size(412, 915);
            tester.view.viewPadding = const FakeViewPadding(top: 26, bottom: 24);
            addTearDown(tester.view.reset);

            final ctrl = _RapidSidebarHost(glassTier: tier);
            await tester.pumpWidget(
              ProviderScope(
                overrides: [appProvider.overrideWith((_) => ctrl)],
                child: const GrassBagApp(skipLaunchGate: true),
              ),
            );

            try {
              // Let initial layout & deferred drawer prewarm settle.
              await _pumpFrames(tester, totalMs: 720, stepMs: stepMs);

              // 1. 0ms window: tap open then immediately tap top-left button again before Frame 1.
              await tester.tap(find.byKey(_phoneDrawerBtn).hitTestable());
              await tester.tap(find.byKey(_phoneDrawerBtn).hitTestable());
              await _assertPhoneMainUiInteractive(
                tester,
                stepMs: stepMs,
                probeText: 'win-0ms-double-tap',
              );

              // 2. 0ms window with Android Back before Frame 1.
              await tester.tap(find.byKey(_phoneDrawerBtn).hitTestable());
              await tester.binding.handlePopRoute();
              await _assertPhoneMainUiInteractive(
                tester,
                stepMs: stepMs,
                probeText: 'win-0ms-back',
              );

              // 3. Mid-flight & settled windows: 16ms, 50ms, 100ms, 150ms, 500ms -> tap scrim.
              for (final delayMs in [16, 50, 100, 150, 500]) {
                await tester.tap(find.byKey(_phoneDrawerBtn).hitTestable());
                // Frame 0 anchors Ticker._startTime; subsequent ticks advance actual elapsed time.
                await tester.pump();
                await _pumpFrames(tester, totalMs: delayMs, stepMs: stepMs);

                // Scrim must be mounted and immediately tappable to dismiss.
                final scrim = find.byKey(_drawerScrim);
                expect(
                  scrim,
                  findsOneWidget,
                  reason: 'Scrim should be mounted at ${delayMs}ms after opening',
                );
                await tester.tapAt(const Offset(372, 420));

                await _assertPhoneMainUiInteractive(
                  tester,
                  stepMs: stepMs,
                  probeText: 'win-${delayMs}ms-scrim',
                );
              }

              // 4. Mid-flight close via Android Back at 50ms & 120ms.
              for (final delayMs in [50, 120]) {
                await tester.tap(find.byKey(_phoneDrawerBtn).hitTestable());
                await tester.pump();
                await _pumpFrames(tester, totalMs: delayMs, stepMs: stepMs);
                await tester.binding.handlePopRoute();
                await _assertPhoneMainUiInteractive(
                  tester,
                  stepMs: stepMs,
                  probeText: 'win-${delayMs}ms-back',
                );
              }

              // 5. Left-edge partial drag aborted immediately -> must not trap invisible scrim.
              await tester.dragFrom(const Offset(8, 360), const Offset(48, 0));
              await _assertPhoneMainUiInteractive(
                tester,
                stepMs: stepMs,
                probeText: 'edge-abort',
              );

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

    testWidgets(
      'Phone 10x consecutive rapid open/close spam at 120Hz never stalls or leaks scrim',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 915);
        tester.view.viewPadding = const FakeViewPadding(top: 26, bottom: 24);
        addTearDown(tester.view.reset);

        final ctrl = _RapidSidebarHost(glassTier: GrassBagGlassTier.liquid);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [appProvider.overrideWith((_) => ctrl)],
            child: const GrassBagApp(skipLaunchGate: true),
          ),
        );

        try {
          await _pumpFrames(tester, totalMs: 720, stepMs: 8);

          const openDelays = [16, 32, 48, 80, 120, 24, 64, 96, 40, 16];
          for (var i = 0; i < openDelays.length; i++) {
            await tester.tap(find.byKey(_phoneDrawerBtn).hitTestable());
            await _pumpFrames(tester, totalMs: openDelays[i], stepMs: 8);
            if (i.isEven) {
              await tester.tapAt(const Offset(375, 440));
            } else {
              await tester.binding.handlePopRoute();
            }
            // Wait only briefly between cycles to stress overlapping reversals,
            // then allow final settle on the last cycle.
            await _pumpFrames(tester, totalMs: i == openDelays.length - 1 ? 560 : 280, stepMs: 8);
          }

          await _assertPhoneMainUiInteractive(
            tester,
            stepMs: 8,
            probeText: 'after-10x-spam',
          );

          // Confirm drawer can still open cleanly again right after the stress loop.
          await tester.tap(find.byKey(_phoneDrawerBtn).hitTestable());
          await _pumpFrames(tester, totalMs: 560, stepMs: 8);
          expect(find.byKey(_drawerNewChatBtn).hitTestable(), findsOneWidget);
          await tester.tapAt(const Offset(375, 440));
          await _assertPhoneMainUiInteractive(
            tester,
            stepMs: 8,
            probeText: 'reopened-and-closed',
          );
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 20));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'Closing-tail scrim releases main UI hit-testing as soon as drawer crosses focus threshold',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 915);
        tester.view.viewPadding = const FakeViewPadding(top: 26, bottom: 24);
        addTearDown(tester.view.reset);

        final ctrl = _RapidSidebarHost(glassTier: GrassBagGlassTier.liquid);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [appProvider.overrideWith((_) => ctrl)],
            child: const GrassBagApp(skipLaunchGate: true),
          ),
        );

        try {
          await _pumpFrames(tester, totalMs: 720, stepMs: 8);

          // Open for 24ms (~6.5% open) then immediately dismiss.
          await tester.tap(find.byKey(_phoneDrawerBtn).hitTestable());
          await _pumpFrames(tester, totalMs: 24, stepMs: 8);
          await tester.tapAt(const Offset(372, 420));

          // After just 48ms of closing, v is well below _phoneDrawerFocusThreshold (0.06)
          // even while the sub-pixel tail is still animating — main controls must already respond!
          await _pumpFrames(tester, totalMs: 48, stepMs: 8);
          expect(_composerEditable().hitTestable(), findsOneWidget);
          expect(find.byKey(_phoneDrawerBtn).hitTestable(), findsOneWidget);

          // Settle completely and confirm zero residual scrim.
          await _pumpFrames(tester, totalMs: 520, stepMs: 8);
          expect(find.byKey(_drawerScrim), findsNothing);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 20));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );

    testWidgets(
      'Tablet rapid sidebar toggles and Phone->Tablet->Phone resize never stall or trap Back',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1024, 768);
        addTearDown(tester.view.reset);

        final ctrl = _RapidSidebarHost(glassTier: GrassBagGlassTier.liquid);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [appProvider.overrideWith((_) => ctrl)],
            child: const GrassBagApp(skipLaunchGate: true),
          ),
        );

        try {
          await _pumpFrames(tester, totalMs: 500, stepMs: 8);
          expect(find.byKey(_tabletDrawerBtn).hitTestable(), findsOneWidget);

          // Rapidly toggle tablet sidebar across 16ms / 48ms / 96ms mid-flight reversals.
          for (final delayMs in [16, 48, 96, 24]) {
            await tester.tap(find.byKey(_tabletDrawerBtn).hitTestable());
            await _pumpFrames(tester, totalMs: delayMs, stepMs: 8);
            await tester.tap(find.byKey(_tabletDrawerBtn).hitTestable());
            await _pumpFrames(tester, totalMs: delayMs, stepMs: 8);
          }

          await _pumpFrames(tester, totalMs: 600, stepMs: 8);
          expect(_composerEditable().hitTestable(), findsOneWidget);
          await tester.tap(_composerEditable().hitTestable());
          await tester.enterText(_composerEditable(), 'tablet-responsive');
          await tester.pump();
          expect(
            tester.widget<EditableText>(_composerEditable()).controller.text,
            'tablet-responsive',
          );

          // Switch to Phone, trigger drawer open, rotate to Tablet mid-flight, then back to Phone.
          tester.view.physicalSize = const Size(412, 915);
          await _pumpFrames(tester, totalMs: 80, stepMs: 8);
          await tester.tap(find.byKey(_phoneDrawerBtn).hitTestable());
          await _pumpFrames(tester, totalMs: 32, stepMs: 8);

          tester.view.physicalSize = const Size(1024, 768);
          await _pumpFrames(tester, totalMs: 64, stepMs: 8);

          tester.view.physicalSize = const Size(412, 915);
          await _pumpFrames(tester, totalMs: 64, stepMs: 8);

          expect(find.byKey(_drawerScrim), findsNothing);
          expect(find.byKey(_phoneDrawerBtn).hitTestable(), findsOneWidget);
          expect(_composerEditable().hitTestable(), findsOneWidget);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 20));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  });
}
