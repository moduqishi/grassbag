import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _plusButton = ValueKey('composer-plus-btn');
const _plusDeck = ValueKey('plus-deck-open');
const _permissionRow = ValueKey('composer-plus-permission');
const _reference = ValueKey('composer-plus-reference');
const _unchangedDraft = '未发送的离线测试草稿';

class _OverlayChat extends GrassBagController {
  _OverlayChat() {
    state = state.copyWith(
      onboardingCompleted: true,
      glassTier: GrassBagGlassTier.liquid,
      nativeStatusHydrated: true,
      initialDomainsHydrated: true,
      connectionPhase: ConnectionPhase.connected,
      hosts: [state.localHost.copyWith(online: true, bridged: true)],
      activeSessionId: 'overlay-reading',
      modelName: 'Synthetic overlay fixture',
      sessions: const [
        ChatSessionItem(id: 'overlay-reading', title: '离线阅读轨迹', group: '今天'),
      ],
      turns: [
        for (var i = 0; i < 7; i++)
          NormalizedTurn(
            turnId: 'overlay-$i',
            status: 'completed',
            userMessage: NormalizedUserMessage(id: 'p-$i', text: '第 $i 条记录'),
            assistantText: '对话保持原位\n\n${'只有合成文本，用来检查面板后面的文字。\n\n' * 5}',
          ),
      ],
    );
  }

  @override
  Future<void> probeAndRefreshHost(String id) async {}
}

Future<void> _frames(WidgetTester t, int n) async {
  for (var i = 0; i < n; ++i) {
    await t.pump(const Duration(milliseconds: 16));
  }
}

Future<void> _realApp(
  WidgetTester t, {
  bool reduce = false,
  required Future<void> Function(_OverlayChat ctrl, Finder editor) body,
}) async {
  t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = const Size(412, 915);
  t.view.viewPadding = const FakeViewPadding(top: 26, bottom: 24);
  t.platformDispatcher.accessibilityFeaturesTestValue =
      FakeAccessibilityFeatures(disableAnimations: reduce);
  addTearDown(t.view.reset);
  addTearDown(t.platformDispatcher.clearAccessibilityFeaturesTestValue);
  final ctrl = _OverlayChat();
  await t.pumpWidget(ProviderScope(
    overrides: [appProvider.overrideWith((_) => ctrl)],
    child: const GrassBagApp(skipLaunchGate: true),
  ));
  final editor = find.byType(EditableText).first;
  try {
    await _frames(t, 20);
    await t.enterText(editor, _unchangedDraft);
    t.view.viewInsets = const FakeViewPadding(bottom: 318);
    await _frames(t, 24);
    expect(t.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
    await body(ctrl, editor);
    expect(t.widget<EditableText>(editor).controller.text, _unchangedDraft);
    expect(ctrl.state.pendingOutbox, isEmpty);
    expect(ctrl.state.activeSessionId, 'overlay-reading');
    expect(t.takeException(), isNull);
  } finally {
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 20));
  }
}

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
  });
  tearDown(
      () => GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null);
  final android = TargetPlatformVariant.only(TargetPlatform.android);
  final plus = find.byKey(_plusButton);
  final panel = find.byKey(_plusDeck);

  for (final reduce in [false, true]) {
    testWidgets(
        'rapid close and reopen owns one plus surface (reduced: $reduce)',
        (t) => _realApp(t, reduce: reduce, body: (ctrl, editor) async {
              await t.tap(plus.hitTestable());
              await _frames(t, 18);
              expect(panel, findsOneWidget);
              expect(t.widget<EditableText>(editor).focusNode.hasFocus, isTrue);

              await t.tap(plus.hitTestable());
              await t.pump();
              await _frames(t, 2);
              if (!reduce) {
                expect(panel, findsOneWidget); // still painting its exit
              }
              double lens() => t
                  .widget<KyantLiquidGlass>(find
                      .descendant(
                          of: panel, matching: find.byType(KyantLiquidGlass))
                      .first)
                  .visibility;
              final closingProgress = reduce ? 0.0 : lens();
              if (!reduce) {
                expect(closingProgress, allOf(greaterThan(0.5), lessThan(1)));
              }
              await t.tap(plus.hitTestable());
              await t.pump();
              if (panel.evaluate().length == 1 && !reduce) {
                expect(lens(), closeTo(closingProgress, 0.001));
              }
              final simultaneous = <int>[];
              for (var i = 0; i < 12; i++) {
                simultaneous.add(panel.evaluate().length);
                await _frames(t, 1);
              }
              expect(simultaneous, everyElement(1),
                  reason:
                      'Deck count on successive display frames: $simultaneous');
              expect(lens(), 1.0);
              expect(t.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
            }),
        variant: android);
  }

  testWidgets(
      'a closing plus menu cannot activate its still painted actions',
      (t) => _realApp(t, body: (ctrl, editor) async {
            await t.tap(plus.hitTestable());
            await _frames(t, 16);
            final action = find.byKey(_permissionRow);
            expect(action.hitTestable(), findsOneWidget);
            await t.tap(plus.hitTestable());
            await t.pump();
            await _frames(t, 2);
            expect(
                action, findsOneWidget); // reversal has not disposed the child
            expect(action.hitTestable(), findsNothing,
                reason:
                    'Once closed, a still-painted menu is not an action target.');
            expect(t.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
          }),
      variant: android);

  testWidgets(
    'the Android deck hands its single surface to reference suggestions',
    (t) => _realApp(t, body: (ctrl, editor) async {
      await t.tap(plus.hitTestable());
      await _frames(t, 18);
      await t.tap(find.byKey(_reference).hitTestable());
      await t.pump();
      expect(panel, findsNothing);
      expect(find.byKey(const ValueKey('suggestions-box')), findsOneWidget);
      expect(
          t.widget<EditableText>(editor).controller.text, '$_unchangedDraft @');
      expect(t.widget<EditableText>(editor).focusNode.hasFocus, isTrue);

      await t.enterText(editor, _unchangedDraft);
      await _frames(t, 12);
      expect(find.byKey(const ValueKey('suggestions-box')), findsNothing);
    }),
    variant: android,
  );

  testWidgets(
    'enabling Reduce Motion during a closing Android deck removes it',
    (t) => _realApp(t, body: (ctrl, editor) async {
      await t.tap(plus.hitTestable());
      await _frames(t, 18);
      await t.binding.handlePopRoute();
      await t.pump();
      await _frames(t, 2);
      expect(panel, findsOneWidget);

      t.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      await t.pump();
      expect(panel, findsNothing);
      await t.tap(plus.hitTestable());
      await t.pump();
      expect(panel, findsOneWidget);
      expect(find.byKey(_permissionRow).hitTestable(), findsOneWidget);
      expect(t.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
    }),
    variant: android,
  );
}
