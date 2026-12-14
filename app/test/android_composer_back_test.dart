import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _exitHint = '再按一次返回退出 GrassBag';

void main() {
  for (final scenario in [
    'ordinary',
    'temporary',
    'no soft keyboard',
    'refocused without soft keyboard',
    'visible IME'
  ]) {
    testWidgets('Android composer Back: $scenario', (tester) async {
      GrassBagController.disableAutoAppUpdateCheck = true;
      SharedPreferences.setMockInitialValues({});
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(412, 915);
      tester.view.viewInsets = FakeViewPadding.zero;
      addTearDown(tester.view.reset);

      var platformExitCalls = 0;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'SystemNavigator.pop') platformExitCalls++;
        return null;
      });
      addTearDown(() =>
          messenger.setMockMethodCallHandler(SystemChannels.platform, null));

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.setGlassTier(GrassBagGlassTier.solid);
      ctrl.state = ctrl.state.copyWith(onboardingCompleted: true);
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: const GrassBagApp(skipLaunchGate: true),
      ));
      await tester.pump(const Duration(milliseconds: 180));

      final isTemp = scenario == 'temporary';
      if (isTemp) {
        ctrl.startTemporaryChat(announce: false);
        await tester.pump(const Duration(milliseconds: 180));
        expect(ctrl.state.isTemporaryChat, isTrue);
      }
      final edit = find
          .descendant(
            of: find.byType(GrassBagShell),
            matching: find.byType(EditableText),
          )
          .first;
      final draft = 'synthetic $scenario draft 253';
      await tester.enterText(edit, draft);
      await tester.pump();
      final field = tester.widget<EditableText>(edit);
      expect(field.focusNode.hasFocus, isTrue);

      final everVisible = scenario != 'no soft keyboard';
      if (everVisible) {
        tester.view.viewInsets = const FakeViewPadding(bottom: 310);
        await tester.pump(const Duration(milliseconds: 180));
      }
      final remainsVisible = scenario == 'visible IME';
      final refocused = scenario == 'refocused without soft keyboard';
      if (everVisible && !remainsVisible) {
        // Android's IME consumes its own first Back: Flutter gets only the
        // new insets, with this editor still focused. Don't call popRoute yet.
        tester.view.viewInsets = FakeViewPadding.zero;
        await tester.pump(const Duration(milliseconds: 180));
        expect(field.focusNode.hasFocus, isTrue);
      }
      if (refocused) {
        field.focusNode.unfocus();
        await tester.pump();
        field.focusNode.requestFocus();
        await tester.pump();
        expect(field.focusNode.hasFocus, isTrue);
      }
      try {
        await tester.binding.handlePopRoute();
        await tester.pump(const Duration(milliseconds: 160));
        expect(field.focusNode.hasFocus, isFalse);
        expect(field.controller.text, draft);
        expect(ctrl.state.isTemporaryChat, isTemp);
        expect(platformExitCalls, 0);
        if (!everVisible || remainsVisible || refocused) {
          expect(ctrl.state.toast?.text, isNot(_exitHint));
          return;
        }
        expect(ctrl.state.toast?.text, _exitHint);
        if (isTemp) {
          final prefs = await SharedPreferences.getInstance();
          expect(
              prefs
                  .getKeys()
                  .any((key) => prefs.get(key).toString().contains(draft)),
              isFalse);
        }
        await tester.binding.handlePopRoute();
        await tester.pump();
        expect(platformExitCalls, 1,
            reason: 'The existing root exit still takes two navigation Backs');
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 16));
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }
}
