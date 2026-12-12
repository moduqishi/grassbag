import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/theme/apple_native_widgets.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'support/editor_runner.dart';

void main() {
  late EditorRunner runner;
  late TextEditingController controller;
  late FocusNode focus;
  late List<String> actions;
  late bool current;
  setUp(() {
    runner = EditorRunner()..install();
    controller = TextEditingController();
    focus = FocusNode();
    current = true;
    actions = [];
    GrassBagAppleNativeUi.enabled.value = true;
  });
  tearDown(() {
    controller.dispose();
    focus.dispose();
    GrassBagAppleNativeUi.enabled.value = true;
  });

  Widget host({int scope = 1, int lines = 4}) => MaterialApp(
        theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light)
            .toMaterialTheme(),
        builder: (_, child) => GbPageRoot(child: child!),
        home: Scaffold(
            body: Center(
                child: SizedBox(
                    width: 320,
                    child: GbComposerEditor(
                      key: ValueKey(scope),
                      controller: controller,
                      focusNode: focus,
                      maxLines: lines,
                      placeholder: '消息',
                      enterToSend: true,
                      hardwareSend: true,
                      private: scope == 1,
                      inScope: () => current,
                      plainText: (s) =>
                          !s.contains('@') && !s.contains('\ue101'),
                      onCommand: actions.add,
                      fallback:
                          TextField(controller: controller, focusNode: focus),
                    )))),
      );

  for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
    testWidgets(
        'native editor UTF16, composition, selection, focus, height, idle and close',
        (tester) async {
      await tester.pumpWidget(host());
      await tester.pumpAndSettle();
      expect(runner.editors, hasLength(1));
      expect(runner.last['style']['private'], true);
      expect(runner.last['style']['hintColor'], isA<int>());
      expect(runner.last['text'], '');
      expect(await runner.emit('focus', {'focused': true}), true);
      await tester.pump();
      expect(focus.hasFocus, true);
      const value = '你🍰pin';
      final before = runner.frames.length;
      expect(await runner.edit(value, mark: 3, limit: 6), true);
      expect(controller.value.composing, const TextRange(start: 3, end: 6));
      expect(await runner.emit('command', {'command': 'send'}), false);
      expect(await runner.edit(value, start: 2, end: 3), false);
      expect(await runner.edit(value, mark: 0, limit: 9), false);
      expect(await runner.edit('你🍰拼', start: 1, end: 3), true);
      expect(controller.selection,
          const TextSelection(baseOffset: 1, extentOffset: 3));
      expect(actions, isEmpty);
      expect(await runner.emit('command', {'command': 'route'}), false);
      expect(await runner.emit('command', {'command': 'paste'}), true);
      expect(await runner.emit('command', {'command': 'send'}), true);
      expect(actions, ['paste', 'send']);
      expect(await runner.emit('height', {'height': 71.0}), true);
      await tester.pump();
      expect(tester.getSize(find.byType(GbComposerEditor)).height, 71);
      await tester.pump(const Duration(seconds: 5));
      expect(runner.frames, hasLength(before),
          reason: 'no local echo or idle traffic');
      final epoch = runner.last['epoch'] as int;
      controller.clear();
      expect(await runner.edit('stale', epoch: epoch), false);
      await tester.pump();
      expect(runner.last['text'], '');
      expect(runner.last['epoch'], greaterThan(epoch));
      expect(controller.text, '');
      current = false;
      expect(await runner.edit('private from old session'), false);
      final old = runner.editors.last;
      focus.unfocus();
      await tester.pump();
      current = true;
      await tester.pumpWidget(host(scope: 2));
      await tester.pumpAndSettle();
      expect(runner.last['style']['private'], false);
      expect(runner.disposed, contains(old.name));
      expect(await runner.edit('late', channel: old), false);
      expect(controller.text, '');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(runner.disposed, hasLength(2));
    }, variant: TargetPlatformVariant.only(platform));
  }

  testWidgets(
      'a token caused by paste never goes to Swift; keep focus in complete fallback',
      (tester) async {
    await tester.pumpWidget(host());
    await tester.pumpAndSettle();
    expect(await runner.emit('focus', {'focused': true}), true);
    await tester.pump();
    controller.addListener(() {
      if (controller.text == '@asset') {
        controller.value = const TextEditingValue(
            text: '\ue101', selection: TextSelection.collapsed(offset: 1));
      }
    });
    expect(await runner.edit('@asset'), true);
    await tester.pump();
    await tester.pump();
    expect(controller.text, '\ue101');
    expect(runner.frames.toString(), isNot(contains('\ue101')));
    expect(find.byType(TextField), findsOneWidget);
    expect(focus.hasFocus, true);
    expect(runner.disposed, hasLength(1));
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('old runner and applying failure never blank a draft',
      (tester) async {
    controller.text = '保留完整的草稿';
    runner.version = 0;
    await tester.pumpWidget(host());
    await tester.pumpAndSettle();
    expect(runner.editors, isEmpty);
    expect(find.byType(TextField), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    runner.version = 1;
    runner.reject = true;
    await tester.pumpWidget(host());
    await tester.pumpAndSettle();
    expect(runner.editors, hasLength(1));
    expect(find.byType(TextField), findsOneWidget);
    expect(controller.text, '保留完整的草稿');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('marked @ text is never replaced in the middle of composition',
      (tester) async {
    await tester.pumpWidget(host());
    await tester.pumpAndSettle();
    expect(await runner.edit('@p', mark: 1, limit: 2), true);
    await tester.pumpWidget(host(lines: 2));
    await tester.pump();
    expect(runner.last.containsKey('text'), false);
    expect(runner.disposed, isEmpty);
    expect(controller.value.composing.isValid, true);
    expect(await runner.edit('@拼'), true);
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsOneWidget);
    expect(controller.text, '@拼');
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));
}
