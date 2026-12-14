import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Controller extends GrassBagController {
  final List<bool> planCalls = [];

  @override
  Future<bool> setPlanMode(bool enabled) async {
    planCalls.add(enabled);
    return super.setPlanMode(enabled);
  }
}

Finder findKey(String name) => find.byKey(ValueKey(name));

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
  });

  for (final temporary in [false, true]) {
    testWidgets(
      'Android plus: keep editor, expose plan and permissions without More in ${temporary ? 'Temporary' : 'ordinary'} GrassBagApp',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(412, 915);
        addTearDown(tester.view.reset);
        final ctrl = _Controller();
        ctrl.state = ctrl.state.copyWith(
          onboardingCompleted: true,
          glassTier: GrassBagGlassTier.solid,
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [appProvider.overrideWith((_) => ctrl)],
            child: const GrassBagApp(skipLaunchGate: true),
          ),
        );
        await tester.pumpAndSettle();
        if (temporary) {
          ctrl.startTemporaryChat(announce: false);
          await tester.pumpAndSettle();
        }
        final edit = find.byType(EditableText).first;
        const draft = 'Existing synthetic unsent text 927';
        try {
          await tester.enterText(edit, draft);
          tester.view.viewInsets = const FakeViewPadding(bottom: 310);
          await tester.pumpAndSettle();
          final anchor = findKey('composer-plus-btn');
          await tester.tap(anchor);
          await tester.pumpAndSettle();
          expect(tester.widget<EditableText>(edit).focusNode.hasFocus, isTrue);
          expect(tester.widget<EditableText>(edit).controller.text, draft);
          final pill = tester.getRect(findKey('composer-pill'));
          final bar = findKey('plus-deck-open');
          expect(tester.getRect(bar).bottom, lessThanOrEqualTo(pill.top + 1));
          expect(pill.bottom, lessThanOrEqualTo(605));
          for (final id in [
            'gallery',
            'camera',
            'file',
            'terminal',
            'reference',
            'command',
            'more',
            'permission',
            'plan',
          ]) {
            final button = findKey('composer-plus-$id');
            expect(button.hitTestable(), findsOneWidget);
            expect(
              tester.getSize(button).shortestSide,
              greaterThanOrEqualTo(48),
            );
          }
          final plan = findKey('composer-plus-plan');
          await tester.tap(plan);
          await tester.pumpAndSettle();
          expect(ctrl.planCalls, [true]);
          expect(ctrl.state.planMode, isTrue);
          expect(tester.widget<EditableText>(edit).focusNode.hasFocus, isTrue);
          await tester.tap(findKey('composer-plus-more'));
          await tester.pumpAndSettle();
          expect(findKey('composer-plus-preset'), findsOneWidget);
          expect(findKey('composer-plus-editor'), findsOneWidget);
          expect(findKey('composer-plus-team'), findsOneWidget);
          await tester.tap(findKey('composer-plus-back'));
          await tester.pumpAndSettle();
          await tester.tap(findKey('composer-plus-permission'));
          tester.view.viewInsets = FakeViewPadding.zero;
          await tester.pumpAndSettle();
          expect(findKey('plus-deck-open'), findsNothing);
          expect(find.text('操作权限'), findsOneWidget);
          expect(find.text('只读模式'), findsOneWidget);
          expect(ctrl.state.activePermission.risky, isFalse);
          expect(ctrl.state.isTemporaryChat, temporary);
          await tester.binding.handlePopRoute();
          await tester.pumpAndSettle();
          expect(tester.widget<EditableText>(edit).controller.text, draft);
          if (temporary) {
            final prefs = await SharedPreferences.getInstance();
            expect(
              prefs.getKeys().any(
                (k) => prefs.get(k).toString().contains(draft),
              ),
              isFalse,
            );
          }
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump(const Duration(seconds: 12));
        }
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  }
}
