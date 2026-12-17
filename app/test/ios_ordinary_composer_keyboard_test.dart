import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';

import 'support/editor_runner.dart';

Finder _key(String key) => find.byKey(ValueKey(key));

class _Controller extends GrassBagController {
  final cancelledPicks = <String>[];

  @override
  Future<void> pickComposerAttachment({required String source}) async {
    cancelledPicks.add(source); // Model the native picker being dismissed without a selection.
  }
}

Future<_Controller> _mount(WidgetTester tester, Size size, {double top = 47, double bottom = 34}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.view.viewPadding = FakeViewPadding(top: top, bottom: bottom);
  addTearDown(tester.view.reset);
  final ctrl = _Controller();
  ctrl.state = ctrl.state.copyWith(
    onboardingCompleted: true,
    glassTier: GrassBagGlassTier.solid,
  );
  await tester.pumpWidget(ProviderScope(
    overrides: [appProvider.overrideWith((_) => ctrl)],
    child: const GrassBagApp(skipLaunchGate: true),
  ));
  await tester.pumpAndSettle();
  return ctrl;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });
  tearDown(() => GrassBagController.disableAutoAppUpdateCheck = false);

  for (final layout in [
    (
      name: 'iPhone narrow',
      platform: TargetPlatform.iOS,
      size: const Size(375, 812),
      top: 47.0,
      bottom: 34.0
    ),
    (
      name: 'iPad landscape',
      platform: TargetPlatform.iOS,
      size: const Size(1194, 834),
      top: 24.0,
      bottom: 20.0
    ),
    (
      name: 'Android control',
      platform: TargetPlatform.android,
      size: const Size(412, 915),
      top: 24.0,
      bottom: 24.0
    ),
  ]) {
    testWidgets('ordinary first draft keeps the editor while browsing +: ${layout.name}', (tester) async {
      final ctrl = await _mount(tester, layout.size, top: layout.top, bottom: layout.bottom);
      final editor = find.byType(EditableText).first;
      final anchor = _key('composer-plus-btn');
      const draft = '未发送的第一句';
      try {
        expect(ctrl.state.isTemporaryChat, isFalse);
        await tester.enterText(editor, draft);
        tester.view.viewInsets = const FakeViewPadding(bottom: 310);
        await tester.pumpAndSettle();
        final focus = tester.widget<EditableText>(editor).focusNode;
        expect(focus.hasFocus, isTrue);
        expect(anchor.hitTestable(), findsOneWidget);
        await tester.tap(anchor);
        await tester.pumpAndSettle();
        expect(_key('plus-deck-open'), findsOneWidget);
        expect(focus.hasFocus, isTrue, reason: 'browsing the menu must not unfocus a ready editor');
        expect(tester.widget<EditableText>(editor).controller.text, draft);
        final composer = tester.getRect(_key('composer-pill'));
        final deck = tester.getRect(_key('plus-deck-open'));
        expect(deck.bottom, lessThanOrEqualTo(composer.top + 1));
        expect(composer.bottom, lessThanOrEqualTo(layout.size.height - 310 + 1));
        expect(deck.top, greaterThanOrEqualTo(layout.top));
        for (final label in ['相册', '拍照', '文件']) {
          final text = find.text(label).hitTestable();
          expect(text, findsOneWidget);
          if (layout.platform == TargetPlatform.iOS) {
            final target = find.ancestor(of: text, matching: find.byType(GrassBagSpringTap)).first;
            expect(tester.getSize(target).shortestSide, greaterThanOrEqualTo(44));
          }
        }
        await tester.tap(anchor);
        await tester.pumpAndSettle();
        expect(_key('plus-deck-open'), findsNothing);
        expect(focus.hasFocus, isTrue);
        const continued = '$draft，接着写';
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
              text: continued, selection: TextSelection.collapsed(offset: continued.length)),
        );
        await tester.pumpAndSettle();
        expect(tester.widget<EditableText>(editor).controller.text, continued);
        expect(ctrl.state.activeSessionId, isNull);
        if (layout.platform == TargetPlatform.iOS) {
          await tester.tap(anchor);
          await tester.pumpAndSettle();
          await tester.tap(find.text('文件').hitTestable());
          await tester.pumpAndSettle();
          expect(ctrl.cancelledPicks, ['file']);
          expect(ctrl.state.pendingAttachments, isEmpty);
          expect(tester.widget<EditableText>(editor).controller.text, continued);
          // A cancel may restore iPad focus. The synthetic callback proves
          // dispatch and draft retention, not the UIKit first-responder timing.
        }
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 12));
      }
    }, variant: TargetPlatformVariant.only(layout.platform));
  }

  testWidgets('ordinary iPhone compact layout yields the keyboard to the attachment menu', (tester) async {
    final ctrl = await _mount(tester, const Size(812, 375), top: 0, bottom: 21);
    final editor = find.byType(EditableText).first;
    const draft = '横屏普通草稿';
    try {
      await tester.enterText(editor, draft);
      tester.view.viewInsets = const FakeViewPadding(bottom: 180);
      await tester.pumpAndSettle();
      final focus = tester.widget<EditableText>(editor).focusNode;
      expect(focus.hasFocus, isTrue);
      await tester.tap(_key('composer-plus-btn').hitTestable());
      tester.view.viewInsets = FakeViewPadding.zero; // Simulate the OS honoring dismissal.
      await tester.pumpAndSettle();
      expect(focus.hasFocus, isFalse);
      expect(find.text('文件').hitTestable(), findsOneWidget);
      expect(tester.widget<EditableText>(editor).controller.text, draft);
      expect(ctrl.cancelledPicks, isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 12));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('ordinary iPhone native editor protocol keeps focus while browsing +', (tester) async {
    final native = EditorRunner()..install();
    final ctrl = await _mount(tester, const Size(390, 844));
    try {
      expect(native.editors, isNotEmpty);
      final editor = tester.widget<GbComposerEditor>(find.byType(GbComposerEditor));
      expect(await native.emit('focus', {'focused': true}), isTrue);
      expect(await native.edit('输入前缀'), isTrue);
      tester.view.viewInsets = const FakeViewPadding(bottom: 310);
      await tester.pumpAndSettle();
      expect(editor.focusNode.hasFocus, isTrue);
      final callsBeforeMenu = native.frames.length;
      await tester.tap(_key('composer-plus-btn').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('文件').hitTestable(), findsOneWidget);
      expect(editor.focusNode.hasFocus, isTrue);
      expect(native.frames.skip(callsBeforeMenu).any((payload) => payload['focus'] == false), isFalse);
      expect(await native.edit('输入前缀接着写'), isTrue);
      expect(editor.controller.text, '输入前缀接着写');
      expect(ctrl.state.activeSessionId, isNull);
      expect(ctrl.cancelledPicks, isEmpty);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 12));
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
