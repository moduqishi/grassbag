import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/chat_empty_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('temporary entry and scope remain readable at 320dp and 2×',
      (tester) async {
    tester.view.physicalSize = const Size(320, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    addTearDown(() => GrassBagController.disableAutoAppUpdateCheck = false);
    const events = MethodChannel('dev.grassbag/native_events');
    const native = MethodChannel('dev.grassbag/native');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(events, (_) async => null);
    messenger.setMockMethodCallHandler(
        native,
        (call) async =>
            call.method == 'ephemeral.clearTempFiles' ? false : null);
    addTearDown(() {
      messenger.setMockMethodCallHandler(events, null);
      messenger.setMockMethodCallHandler(native, null);
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final ctrl = container.read(appProvider.notifier);
    ctrl.startTemporaryChat(announce: false);
    final semantics = tester.ensureSemantics();
    try {
      await tester.pumpWidget(UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
              .toMaterialTheme(),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(2)),
            child: child!,
          ),
          home: Scaffold(body: ChatEmptyState(onSuggestionTap: (_) {})),
        ),
      ));
      await tester.pumpAndSettle();

      final copy = find.textContaining('原件不删，工作区外的修改不撤回');
      expect(copy, findsOneWidget);
      expect(tester.renderObject<RenderParagraph>(copy).didExceedMaxLines,
          isFalse);
      expect(tester.widget<Text>(copy).data, contains('退出时清理聊天、附件和临时工作区'));
      expect(tester.getRect(copy).width, lessThanOrEqualTo(320));
      expect(find.text('退出临时聊天'), findsNothing);
      expect(find.byKey(const ValueKey('empty-workspace-anchor')), findsNothing);
      final tempToggle = find.byKey(const ValueKey('empty-temp-chat-toggle'));
      await tester.ensureVisible(tempToggle);
      await tester.pumpAndSettle();
      expect(tempToggle.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(tempToggle);
      await tester.pump();
      expect(ctrl.state.isTemporaryChat, isFalse);
      await tester.pumpAndSettle();
      expect(ctrl.state.toast?.text, '本机清理未完成');
      expect(ctrl.state.toast?.tone, ToastTone.warn);
      await tester.pump(const Duration(seconds: 7));
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      semantics.dispose();
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));
}
