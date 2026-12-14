import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/common/file_preview_sheet.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _wrapTestApp(
  Widget child, {
  required ProviderContainer container,
  Brightness brightness = Brightness.light,
}) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme(),
      builder: (context, inner) => GlassAccessibilityScope(
        child: inner ?? const SizedBox.shrink(),
      ),
      home: Scaffold(body: child),
    ),
  );
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('Atomic Inline Reference Capsules & Flagship Composer Upgrade', () {
    test(
      'GrassBagComposerTextController hydrates @file, @folder/, @session atomically, ignores Dart annotations & backticks, and round-trips cleanly',
      () {
        final ctrl = GrassBagComposerTextController();
        addTearDown(ctrl.dispose);
        ctrl.rememberSessionLabel('sess-77', '历史重构讨论');

        const input =
            '请结合 @session:sess-77 检查 @app/lib/ui/chat/composer_bar.dart:L10-L25 与 @app/lib/ui/ 目录，注意 `@raw/code.dart` 和 @immutable 注解';
        ctrl.setTextHydratingTokens(input);

        // 1. None of the hydrated paths remain as raw half-deletable characters in `ctrl.text`!
        expect(ctrl.text.contains('composer_bar.dart'), isFalse);
        expect(ctrl.text.contains('sess-77'), isFalse);
        // Annotations & backticked `@` paths are NEVER falsely converted into file pills!
        expect(ctrl.text, contains('`@raw/code.dart`'));
        expect(ctrl.text, contains('@immutable'));

        final tokens = ctrl.activeInlineTokens;
        expect(tokens, hasLength(3));
        expect(tokens[0].isSession, isTrue);
        expect(tokens[0].baseName, '历史重构讨论');
        expect(tokens[1].normalizedKind, 'file');
        expect(tokens[1].baseName, 'composer_bar.dart');
        expect(tokens[1].lineBadge, 'L10-25');
        expect(tokens[2].isFolder, isTrue);
        expect(tokens[2].baseName, 'ui/');

        // 2. Round-trip draft serialization restores canonical `@path` tokens cleanly!
        final serialized = ctrl.serializedText;
        expect(serialized, contains('@session:sess-77'));
        expect(serialized, contains('@app/lib/ui/chat/composer_bar.dart:L10-L25'));
        expect(serialized, contains('@app/lib/ui/'));
        expect(serialized, contains('`@raw/code.dart`'));
        expect(serialized, contains('@immutable'));

        // 3. Wire prompt formats inline session reference as human conversation title without UUID leak!
        final wire = ctrl.serializedWirePrompt;
        expect(wire, contains('「历史重构讨论」'));
        expect(wire.contains('sess-77'), isFalse);
        expect(wire, contains('@app/lib/ui/chat/composer_bar.dart:L10-L25'));
      },
    );

    testWidgets(
      'Inline file pill is 100% atomic (1 Backspace deletes whole block, never half a filename) and disambiguates duplicate basenames',
      (tester) async {
        tester.view.physicalSize = const Size(430, 860);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final appCtrl = container.read(appProvider.notifier);

        final textCtrl = GrassBagComposerTextController();
        final focusNode = FocusNode();
        addTearDown(() {
          textCtrl.dispose();
          focusNode.dispose();
        });

        await tester.pumpWidget(
          _wrapTestApp(
            Align(
              alignment: Alignment.bottomCenter,
              child: ChatComposerDock(
                controller: textCtrl,
                focusNode: focusNode,
                onOpenTerminal: () {},
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        // Insert two files sharing the same basename `index.dart` in different folders!
        appCtrl.insertComposerReference('app/chat/index.dart:L12-L30', showFeedbackToast: false);
        await tester.pumpAndSettle();
        appCtrl.insertComposerReference('packages/core/index.dart', showFeedbackToast: false);
        await tester.pumpAndSettle();

        // Both pills render inline with disambiguating parent folder prefixes (`chat/` and `core/`)!
        expect(textCtrl.activeInlineTokens, hasLength(2));
        expect(textCtrl.text.length, 2); // Literally 2 atomic sentinel chars!
        expect(find.text('chat/'), findsOneWidget);
        expect(find.text('core/'), findsOneWidget);
        expect(find.text('L12-30'), findsOneWidget);
        expect(find.text('index.dart'), findsNWidgets(2));

        // Simulate soft-IME / hardware 1-char Backspace at end of input (`offset == 2`):
        // Deletes the ENTIRE second `core/index.dart` block in ONE keystroke!
        await tester.tap(find.byType(TextField));
        await tester.pump();
        textCtrl.value = TextEditingValue(
          text: textCtrl.text.substring(0, 1),
          selection: const TextSelection.collapsed(offset: 1),
        );
        await tester.pumpAndSettle();

        expect(textCtrl.activeInlineTokens, hasLength(1));
        expect(textCtrl.activeInlineTokens.single.canonicalPath, 'app/chat/index.dart:L12-L30');
        // Now that only 1 `index.dart` remains, parent disambiguation prefix automatically hides!
        expect(find.text('index.dart'), findsOneWidget);
        expect(find.text('chat/'), findsNothing);
        expect(find.text('core/'), findsNothing);

        await tester.pump(const Duration(seconds: 2));
      },
    );

    testWidgets(
      '+ panel opens categorized reference picker, supports multi-pick (+) without closing, and Done strips @ trigger',
      (tester) async {
        tester.view.physicalSize = const Size(430, 860);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final appCtrl = container.read(appProvider.notifier);
        appCtrl.state = appCtrl.state.copyWith(
          connectionPhase: ConnectionPhase.connected,
          workspaceFiles: const [
            WorkspaceFileNode(
              name: 'lib',
              path: 'lib',
              isDir: true,
              children: [
                WorkspaceFileNode(name: 'alpha.dart', path: 'lib/alpha.dart', isDir: false),
                WorkspaceFileNode(name: 'beta.dart', path: 'lib/beta.dart', isDir: false),
              ],
            ),
          ],
        );

        final textCtrl = GrassBagComposerTextController();
        final focusNode = FocusNode();
        addTearDown(() {
          textCtrl.dispose();
          focusNode.dispose();
        });

        await tester.pumpWidget(
          _wrapTestApp(
            Align(
              alignment: Alignment.bottomCenter,
              child: ChatComposerDock(
                controller: textCtrl,
                focusNode: focusNode,
                onOpenTerminal: () {},
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        // References still have a touch route without a permanent extra button.
        expect(find.byKey(const ValueKey('composer-mention-btn')), findsNothing);
        await tester.tap(find.byKey(const ValueKey('composer-plus-btn')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('composer-plus-reference')));
        await tester.pumpAndSettle();
        expect(focusNode.hasFocus, isTrue);
        expect(find.byKey(const ValueKey('plus-deck-open')), findsNothing);
        expect(find.byKey(const ValueKey('mention-cat-all')), findsOneWidget);
        expect(find.byKey(const ValueKey('mention-cat-folder')), findsOneWidget);
        expect(find.text('alpha.dart'), findsOneWidget);
        expect(find.text('beta.dart'), findsOneWidget);

        // 2. Filter to Directories (`目录`) -> surfaces `lib/`!
        await tester.tap(find.byKey(const ValueKey('mention-cat-folder')));
        await tester.pumpAndSettle();
        expect(find.text('lib/'), findsOneWidget);

        // Switch back to Files (`文件`) and multi-pick BOTH `alpha.dart` and `beta.dart` via `+`!
        await tester.tap(find.byKey(const ValueKey('mention-cat-file')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('mention-multipick-lib/alpha.dart')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('mention-multipick-lib/beta.dart')));
        await tester.pumpAndSettle();

        // Picker remains open with `完成 (2)` pill!
        final doneBtn = find.byKey(const ValueKey('mention-done-btn'));
        expect(doneBtn, findsOneWidget);
        expect(find.text('完成 (2)'), findsOneWidget);

        // 3. Tap `完成 (2)` -> closes picker AND strips dangling `@` trigger!
        await tester.tap(doneBtn);
        await tester.pumpAndSettle();

        expect(textCtrl.activeInlineTokens.map((t) => t.canonicalPath).toList(), [
          'lib/alpha.dart',
          'lib/beta.dart',
        ]);
        expect(textCtrl.text.contains('@'), isFalse);
        expect(textCtrl.serializedText, '@lib/alpha.dart @lib/beta.dart');

        await tester.pump(const Duration(seconds: 2));
      },
    );

    testWidgets(
      'File Preview interactive gutter line-range selection updates inline pill in-place to L2-4',
      (tester) async {
        tester.view.physicalSize = const Size(430, 860);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        String? appliedRef;
        late BuildContext hostCtx;

        await tester.pumpWidget(
          _wrapTestApp(
            Builder(
              builder: (ctx) {
                hostCtx = ctx;
                return const SizedBox.expand();
              },
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        showWorkspaceFilePreviewSheet(
          hostCtx,
          path: 'lib/service.dart',
          inlineContent: 'line1();\nline2();\nline3();\nline4();\nline5();\n',
          popOnApplyReference: true,
          onApplyReference: (ref) => appliedRef = ref,
        );
        await tester.pumpAndSettle();

        // Tap gutter line 2, then gutter line 4 -> selects L2-4!
        await tester.tap(find.byKey(const ValueKey('preview-gutter-line-2')));
        await tester.pumpAndSettle();
        expect(find.text('更新 L2'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('preview-gutter-line-4')));
        await tester.pumpAndSettle();
        expect(find.text('更新 L2-4'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('preview-cite-file-btn')));
        await tester.pumpAndSettle();
        expect(appliedRef, 'lib/service.dart:L2-L4');
      },
    );

    testWidgets(
      'Smart paste offers 1-tap code-block wrapping and Fullscreen Editor provides quick Markdown & Reference toolbar',
      (tester) async {
        tester.view.physicalSize = const Size(430, 860);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final textCtrl = GrassBagComposerTextController();
        final focusNode = FocusNode();
        addTearDown(() {
          textCtrl.dispose();
          focusNode.dispose();
        });

        await tester.pumpWidget(
          _wrapTestApp(
            Align(
              alignment: Alignment.bottomCenter,
              child: ChatComposerDock(
                controller: textCtrl,
                focusNode: focusNode,
                onOpenTerminal: () {},
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        // Simulate pasting a 6-line stack trace + `@lib/crash.dart:L42` into TextField!
        await tester.enterText(
          find.byType(TextField),
          'Error in @lib/crash.dart:L42\n  at fn1()\n  at fn2()\n  at fn3()\n  at fn4()\n  at fn5()',
        );
        await tester.pumpAndSettle();

        // `@lib/crash.dart:L42` auto-tokenized into an atomic inline capsule AND `包裹代码块` pill appears!
        expect(textCtrl.activeInlineTokens.map((t) => t.canonicalPath), contains('lib/crash.dart:L42'));
        final wrapBtn = find.byKey(const ValueKey('composer-wrap-code-btn'));
        expect(wrapBtn, findsOneWidget);

        await tester.tap(wrapBtn);
        await tester.pumpAndSettle();
        expect(textCtrl.text.startsWith('```\n'), isTrue);
        expect(textCtrl.text.contains('\n```\n'), isTrue);
        expect(find.byKey(const ValueKey('composer-wrap-code-btn')), findsNothing);

        // Open Fullscreen Long-Form Editor -> verify Formatting & Reference toolbar!
        await tester.tap(find.byKey(const ValueKey('composer-expand-editor-btn')));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('expanded-editor-ref-btn')), findsOneWidget);
        expect(find.byKey(const ValueKey('expanded-editor-inline-code-btn')), findsOneWidget);
        expect(find.byKey(const ValueKey('expanded-editor-code-block-btn')), findsOneWidget);
        expect(find.byKey(const ValueKey('expanded-editor-undo-btn')), findsOneWidget);

        await tester.tap(find.text('收起'));
        await tester.pumpAndSettle();

        // Sent UserMessageBubble renders compact inline pill without duplicating top-row chip!
        await tester.pumpWidget(
          _wrapTestApp(
            SingleChildScrollView(
              child: TurnView(
                turn: const NormalizedTurn(
                  turnId: 't-inline-ref-parity',
                  stableKey: 't-inline-ref-parity',
                  status: 'completed',
                  userMessage: NormalizedUserMessage(
                    id: 'u-inline',
                    text: '请检查 @app/lib/ui/chat/composer_bar.dart:L10-L25 的边界处理',
                    references: [
                      {'kind': 'file', 'path': 'app/lib/ui/chat/composer_bar.dart:L10-L25'},
                      {'kind': 'session', 'path': 'sess-12', 'label': '前序架构讨论'},
                    ],
                  ),
                  assistantText: '已检查完毕。',
                ),
                onOpenTerminal: () {},
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        // Inline file renders ONCE as compact `composer_bar.dart` + `L10-25` (no raw `@app/lib/...` text, no duplicate top chip),
        // while detached session ref `前序架构讨论` renders cleanly in the top pill row!
        expect(find.text('composer_bar.dart'), findsOneWidget);
        expect(find.text('L10-25'), findsOneWidget);
        expect(find.text('前序架构讨论'), findsOneWidget);
        expect(find.textContaining('@app/lib/ui/chat/composer_bar.dart'), findsNothing);

        await tester.pump(const Duration(seconds: 2));
      },
    );
  });
}
