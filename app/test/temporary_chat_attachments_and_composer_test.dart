import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/detail/session_detail_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final lightTheme =
      GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light).toMaterialTheme();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  testWidgets(
    'ChatComposerDock preserves TextField focus and text entry when attachments exist and IME shrinks viewport height across isTightDock thresholds',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final ctrl = container.read(appProvider.notifier);
      ctrl.startTemporaryChat(announce: false);
      ctrl.addPendingAttachment(
        ComposerAttachment(
          id: 'att-android-1',
          name: 'screenshot.png',
          mimeType: 'image/png',
          sizeBytes: 128,
          bytes: Uint8List.fromList(List<int>.filled(128, 7)),
        ),
      );
      expect(container.read(appProvider).pendingAttachments, hasLength(1));

      final textCtrl = TextEditingController();
      final focusNode = FocusNode();
      final maxHeightNotifier = ValueNotifier<double>(560.0);
      addTearDown(() {
        textCtrl.dispose();
        focusNode.dispose();
        maxHeightNotifier.dispose();
      });

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: lightTheme,
            home: Scaffold(
              body: Align(
                alignment: Alignment.bottomCenter,
                child: ValueListenableBuilder<double>(
                  valueListenable: maxHeightNotifier,
                  builder: (_, h, __) => ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: 390.0, maxHeight: h),
                    child: ChatComposerDock(
                      controller: textCtrl,
                      focusNode: focusNode,
                      onOpenTerminal: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Tap TextField and capture EditableTextState before IME shrinks the viewport.
      final fieldFinder = find.byType(TextField);
      expect(fieldFinder, findsOneWidget);
      await tester.tap(fieldFinder);
      await tester.pump();
      expect(focusNode.hasFocus, isTrue);

      final editableBefore = tester.state<EditableTextState>(find.byType(EditableText));

      // Simulate Android soft keyboard rising: maxHeight crosses below 430dp (`isTightDock` flips true)
      // and then below 290dp, then back up above 430dp!
      maxHeightNotifier.value = 340.0;
      await tester.pump();
      expect(focusNode.hasFocus, isTrue, reason: 'crossing 430dp with attachment must not drop focus');
      expect(
        identical(tester.state<EditableTextState>(find.byType(EditableText)), editableBefore),
        isTrue,
        reason: 'EditableText must not be unmounted/remounted when isTightDock flips',
      );

      // Type text while attachment is present and viewport is tight!
      await tester.enterText(fieldFinder, '帮我看下这张截图');
      await tester.pump();
      expect(textCtrl.text, '帮我看下这张截图');
      expect(focusNode.hasFocus, isTrue);

      maxHeightNotifier.value = 240.0;
      await tester.pump();
      expect(focusNode.hasFocus, isTrue);
      expect(
        identical(tester.state<EditableTextState>(find.byType(EditableText)), editableBefore),
        isTrue,
      );

      maxHeightNotifier.value = 560.0;
      await tester.pump();
      expect(focusNode.hasFocus, isTrue);
      expect(textCtrl.text, '帮我看下这张截图');

      // Drain toast timers cleanly.
      await tester.pump(const Duration(seconds: 4));
    },
  );

  test(
    'Temporary Chat clears attachments on reset/exit, blocks workspace switching, and isolates mention cache',
    () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final ctrl = container.read(appProvider.notifier);
      // Seed normal workspace state
      ctrl.setWorkspace('project-alpha');
      expect(container.read(appProvider).activeWorkspace, 'project-alpha');

      // Enter temporary chat and attach a file
      ctrl.startTemporaryChat(announce: false);
      expect(container.read(appProvider).isTemporaryChat, isTrue);
      expect(ctrl.getCachedMentionFilePaths(), isEmpty);

      // Workspace switching & mounting must be blocked inside Temporary Chat!
      ctrl.setWorkspace('project-beta');
      expect(container.read(appProvider).activeWorkspace, 'project-alpha');
      final addOk = await ctrl.addWorkspace('beta', '/tmp/project-beta');
      expect(addOk, isFalse);
      expect(container.read(appProvider).activeWorkspace, 'project-alpha');

      // Add a temporary chat attachment
      ctrl.addPendingAttachment(
        ComposerAttachment(
          id: 'temp-att-1',
          name: 'secret.jpg',
          mimeType: 'image/jpeg',
          sizeBytes: 64,
          bytes: Uint8List.fromList(List<int>.filled(64, 3)),
        ),
      );
      expect(container.read(appProvider).pendingAttachments, hasLength(1));

      // Calling startTemporaryChat again when empty MUST clear stale temp attachments instead of returning early!
      ctrl.startTemporaryChat(announce: false);
      expect(container.read(appProvider).isTemporaryChat, isTrue);
      expect(container.read(appProvider).pendingAttachments, isEmpty);

      // Add another attachment and exit temporary chat -> attachments must be completely purged!
      ctrl.addPendingAttachment(
        ComposerAttachment(
          id: 'temp-att-2',
          name: 'secret2.pdf',
          mimeType: 'application/pdf',
          sizeBytes: 64,
          bytes: Uint8List.fromList(List<int>.filled(64, 9)),
        ),
      );
      expect(container.read(appProvider).pendingAttachments, hasLength(1));

      ctrl.exitTemporaryChat(silent: true);
      expect(container.read(appProvider).isTemporaryChat, isFalse);
      expect(container.read(appProvider).pendingAttachments, isEmpty);

      // Starting another normal New Chat must never resurrect temporary attachments!
      ctrl.startNewChat();
      expect(container.read(appProvider).pendingAttachments, isEmpty);
    },
  );

  testWidgets(
    'Workbench removes useless workspace switcher tile and Temporary Chat blocks showWorkspaceSheet',
    (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      final ctrl = container.read(appProvider.notifier);
      ctrl.setWorkspace('my-secret-workspace');

      // 1. Normal Workbench Files tab must NOT render `'切换或挂载其他工作区'`
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: lightTheme,
            home: SessionDetailContent(
              isTabletPane: false,
              initialTab: 0,
              onOpenTerminal: () {},
              onOpenWebUi: () {},
              onOpenHostDetail: (_) {},
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 4));
      expect(find.text('切换或挂载其他工作区'), findsNothing);

      // 2. Temporary Chat Workbench must NOT show normal workspace name or workspace switcher,
      //    and calling showWorkspaceSheet(forSidebarFilter: false) must be blocked!
      ctrl.startTemporaryChat(announce: false);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('切换或挂载其他工作区'), findsNothing);
      expect(find.textContaining('my-secret-workspace'), findsNothing);
      expect(find.text('无痕临时沙箱'), findsOneWidget);

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: lightTheme,
            home: Consumer(
              builder: (ctx, ref, _) => Scaffold(
                body: TextButton(
                  onPressed: () => showWorkspaceSheet(ctx, ref),
                  child: const Text('trigger-ws-sheet'),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('trigger-ws-sheet'));
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('选择工作区'), findsNothing);
      expect(find.text('浏览与挂载新工作区目录'), findsNothing);

      await tester.pump(const Duration(seconds: 4));
    },
  );
}
