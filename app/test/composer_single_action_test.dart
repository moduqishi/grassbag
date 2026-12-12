import 'dart:async';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/main.dart' show GrassBagApp;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'support/editor_runner.dart';

// Keep the real App, shell, composer and editor channels. The controller's
// final transport boundary only records requests, never sends to a provider.
class _Sink extends GrassBagController {
  final sent = <(String, String, int)>[];
  int stops = 0;
  Completer<bool>? reply;

  @override
  Future<bool> sendPrompt(
    String text, {
    String mode = 'auto',
    List<Map<String, dynamic>>? references,
    bool includePendingAttachments = true,
    List<ComposerAttachment>? explicitAttachments,
    String? rawSerializedText,
    String? quoteText,
    String? quoteSourceLabel,
    String? quoteTurnId,
    bool preserveClearedQueueToDraft = true,
    bool allowEphemeralRecovery = true,
    String? recoveredBubbleKey,
  }) async {
    sent.add((text, mode, state.pendingAttachments.length));
    state = state.copyWith(pendingAttachments: const [], isStreaming: true);
    return reply == null || await reply!.future;
  }

  @override
  void cancelStreaming(
      {bool announce = true, bool restoreQueueToDraft = true}) {
    stops++;
    state = state.copyWith(isStreaming: false);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  final action = find.byKey(const ValueKey('composer-action-btn'));
  final plus = find.byKey(const ValueKey('composer-plus-btn'));
  final pill = find.byKey(const ValueKey('composer-pill'));
  final field = find.byType(EditableText).first;

  Future<void> frame(WidgetTester t) async {
    await t.pump();
    await t.pump(const Duration(milliseconds: 450));
    await t.pump(const Duration(milliseconds: 250));
  }

  Future<_Sink> start(WidgetTester t, {double width = 404}) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = Size(width, 844);
    addTearDown(t.view.reset);
    final ctrl = _Sink();
    final container =
        ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
    addTearDown(container.dispose);
    ctrl.setGlassTier(GrassBagGlassTier.solid);
    await t.pumpWidget(UncontrolledProviderScope(
        container: container, child: const GrassBagApp(skipLaunchGate: true)));
    await frame(t);
    await t.pump(const Duration(seconds: 16));
    const host = ManagedHost(
        id: 'demo',
        isLocal: false,
        name: 'Test',
        address: 'https://demo.invalid',
        latency: '8ms',
        online: true,
        bridged: true);
    ctrl.state = ctrl.state.copyWith(
        hosts: [ctrl.state.localHost, host],
        activeHostId: host.id,
        connectionPhase: ConnectionPhase.connected,
        modelName: 'Sample',
        modelShort: 'Sample',
        activeModelProvider: 'sample',
        activeModelId: 'model',
        routableProviders: const ['sample'],
        modelGroups: const [
          ModelCatalogGroup(
              id: 'sample',
              name: 'Sample',
              routable: true,
              models: [
                ModelCatalogEntry(
                    id: 'model',
                    name: 'Sample',
                    providerId: 'sample',
                    providerName: 'Sample')
              ])
        ],
        sessions: const [ChatSessionItem(id: 'work', title: '排版', group: '今天')],
        activeSessionId: 'work',
        turns: const [
          NormalizedTurn(
              turnId: 't1',
              userMessage: NormalizedUserMessage(id: 'ask', text: '请检查排版。'),
              steps: [],
              assistantText: '我先看一下。')
        ],
        isStreaming: true,
        enterToSendOverride: true,
        workspaceFiles: const [
          WorkspaceFileNode(name: 'test.dart', path: 'test.dart', isDir: false)
        ]);
    await frame(t);
    return ctrl;
  }

  Future<void> end(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    await t.pump(const Duration(seconds: 5));
  }

  void icon(IconData symbol) {
    expect(find.descendant(of: action, matching: find.byIcon(symbol)),
        findsOneWidget);
    expect(find.byKey(const ValueKey('composer-companion-stop-btn')),
        findsNothing);
  }

  testWidgets(
      'shell keeps one stationary control across Stop, queue, steer, whitespace and a rapid second tap',
      (t) async {
    final ctrl = await start(t);
    final bounds = t.getRect(action);
    final dock = t.getRect(pill);
    expect(bounds.size, const Size.square(48));
    expect(t.getSize(plus), const Size.square(48));
    expect(find.byKey(const ValueKey('composer-mention-btn')), findsNothing);
    icon(CupertinoIcons.stop_fill);
    expect(find.bySemanticsLabel('停止生成'), findsOneWidget);
    await t.enterText(field, '   ');
    await t.pump();
    icon(CupertinoIcons.stop_fill);
    await t.enterText(field, '调整字号');
    for (final delta in [0, 16, 50, 130, 220]) {
      await t.pump(Duration(milliseconds: delta));
      expect(t.getRect(action), bounds);
      expect(t.getRect(pill), dock);
      icon(CupertinoIcons.arrow_up);
      expect(
          find.descendant(
              of: action, matching: find.byIcon(CupertinoIcons.stop_fill)),
          findsNothing);
    }
    expect(find.bySemanticsLabel('发送到待发队列'), findsOneWidget);
    await ctrl.setBusyEnterMode('steer');
    await frame(t);
    expect(find.bySemanticsLabel('发送插话'), findsOneWidget);
    await t.tap(action);
    await t.pump();
    expect(ctrl.sent, [('调整字号', 'auto', 0)]);
    icon(CupertinoIcons.stop_fill);
    await t.pump(const Duration(milliseconds: 40));
    await t.tap(action);
    await t.pump();
    expect(ctrl.stops, 0);
    await frame(t);
    await t.tapAt(t.getTopLeft(action) + const Offset(6, 6));
    await frame(t);
    expect(ctrl.stops, 1);
    expect(ctrl.sent, hasLength(1));
    await end(t);
  });

  testWidgets(
      'a pointer down on Send cannot become Stop; attachment alone can queue',
      (t) async {
    final ctrl = await start(t, width: 320);
    await t.enterText(field, 'a');
    await frame(t);
    final pos = t.getRect(action);
    final press = await t.startGesture(pos.center);
    final editor = t.widget<EditableText>(field).controller;
    editor.clear();
    await t.pump();
    await press.up();
    await frame(t);
    expect(ctrl.stops, 0);
    expect(ctrl.sent, isEmpty);
    ctrl.setPendingAttachments(const [
      ComposerAttachment(
          id: 'note', name: 'test.txt', mimeType: 'text/plain', sizeBytes: 6)
    ]);
    await frame(t);
    icon(CupertinoIcons.arrow_up);
    expect(t.getRect(action).center.dx, pos.center.dx);
    await t.tap(action);
    await frame(t);
    expect(ctrl.sent, [('', 'auto', 1)]);
    expect(ctrl.stops, 0);
    await end(t);
  });

  testWidgets(
      'stop remains reachable without clearing the draft; normal dictation lives in +',
      (t) async {
    final ctrl = await start(t);
    await t.enterText(field, '保留这个草稿');
    await frame(t);
    await t.longPress(action);
    await frame(t);
    expect(find.text('本轮后排队'), findsOneWidget);
    expect(find.text('插话引导'), findsOneWidget);
    await t.tap(find.text('仅停止当前生成'));
    await frame(t);
    expect(ctrl.stops, 1);
    expect(t.widget<EditableText>(field).controller.text, '保留这个草稿');
    expect(ctrl.sent, isEmpty);
    expect(
        find.byKey(const ValueKey('composer-inline-voice-btn')), findsNothing);
    await t.tap(plus);
    await frame(t);
    expect(find.text('语音输入'), findsOneWidget);
    await t.tap(find.text('引用文件 / 会话'));
    await frame(t);
    expect(t.widget<EditableText>(field).focusNode.hasFocus, isTrue);
    expect(find.byKey(const ValueKey('mention-cat-all')), findsOneWidget);
    expect(t.widget<EditableText>(field).controller.text, '保留这个草稿 @');
    await end(t);
  });

  testWidgets(
      'composition and key repeats cannot send twice; stopping and reconnect retain input',
      (t) async {
    final ctrl = await start(t);
    await t.enterText(field, 'pin');
    final editor = t.widget<EditableText>(field).controller;
    editor.value =
        editor.value.copyWith(composing: const TextRange(start: 0, end: 3));
    await frame(t);
    await t.tap(action);
    await t.pump();
    expect(ctrl.sent, isEmpty);
    expect(ctrl.stops, 0);
    expect(editor.text, 'pin');
    editor.clearComposing();
    ctrl.state = ctrl.state.copyWith(isStopping: true);
    await frame(t);
    expect(find.bySemanticsLabel('正在停止生成'), findsOneWidget);
    await t.tap(action);
    expect(ctrl.sent, isEmpty);
    expect(editor.text, 'pin');
    ctrl.state = ctrl.state.copyWith(
        isStopping: false,
        isStreaming: true,
        connectionPhase: ConnectionPhase.reconnecting);
    await frame(t);
    await t.tap(action);
    await frame(t);
    expect(ctrl.sent, isEmpty);
    expect(editor.text, 'pin');
    await end(t);
  });

  testWidgets('holding Enter never sends a second prompt or stops a reply',
      (t) async {
    final ctrl = await start(t);
    await t.enterText(field, '第一条');
    await frame(t);
    await t.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await t.pump();
    expect(ctrl.sent, [('第一条', 'auto', 0)]);
    await t.enterText(field, '第二条');
    await t.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await t.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await frame(t);
    expect(ctrl.sent, hasLength(1));
    expect(ctrl.stops, 0);
    expect(t.widget<EditableText>(field).controller.text, '第二条');
    await end(t);
  });

  testWidgets(
      'generation with a follow-up in flight keeps the existing Stop escape hatch',
      (t) async {
    final ctrl = await start(t);
    ctrl.reply = Completer<bool>();
    await t.enterText(field, '排队补充');
    await frame(t);
    await t.tap(action);
    await frame(t);
    await t.enterText(field, '先写下一条');
    await frame(t);
    icon(CupertinoIcons.stop_fill);
    await t.tap(action);
    await t.pump();
    expect(ctrl.stops, 1);
    ctrl.reply!.complete(true);
    await frame(t);
    expect(ctrl.sent, [('排队补充', 'auto', 0)]);
    expect(t.widget<EditableText>(field).controller.text, '先写下一条');
    await end(t);
  });

  testWidgets(
      'long-press + reference restores quick file access; temporary mode hides prior files',
      (t) async {
    final ctrl = await start(t);
    await t.tap(plus);
    await frame(t);
    await t.longPress(find.text('引用文件 / 会话'));
    await frame(t);
    expect(find.text('快捷引用工作区文件'), findsOneWidget);
    expect(find.text('test.dart'), findsOneWidget);
    await t.tap(find.text('test.dart'));
    await frame(t);
    expect(find.byKey(const ValueKey('plus-deck-open')), findsNothing);
    expect(t.widget<EditableText>(field).focusNode.hasFocus, isTrue);
    final editor =
        t.widget<ChatComposerDock>(find.byType(ChatComposerDock)).controller;
    expect((editor as GrassBagComposerTextController).serializedText,
        contains('@test.dart'));
    ctrl.state = ctrl.state.copyWith(isStreaming: false);
    ctrl.startTemporaryChat(announce: false);
    await frame(t);
    await t.tap(plus);
    await frame(t);
    await t.longPress(find.text('引用沙箱文件'));
    await frame(t);
    expect(find.text('快捷引用沙箱文件'), findsOneWidget);
    expect(find.text('test.dart'), findsNothing);
    expect(find.text('搜索沙箱文件 (@)…'), findsOneWidget);
    await t.tapAt(const Offset(15, 75));
    await frame(t);
    await end(t);
  });

  for (final os in [TargetPlatform.iOS, TargetPlatform.macOS]) {
    testWidgets(
        'Apple editor uses a single 44pt action, blocks marked text and hands typed @ to rich input',
        (t) async {
      final native = EditorRunner()..install();
      final ctrl = await start(t);
      expect(native.editors, isNotEmpty);
      expect(t.getSize(action), const Size.square(44));
      expect(await native.emit('focus', {'focused': true}), isTrue);
      expect(await native.edit('pin', mark: 0, limit: 3), isTrue);
      await frame(t);
      await t.tap(action);
      await t.pump();
      expect(ctrl.sent, isEmpty);
      expect(ctrl.stops, 0);
      expect(await native.edit('拼'), isTrue);
      await frame(t);
      icon(CupertinoIcons.arrow_up);
      expect(await native.edit('拼 @'), isTrue);
      await frame(t);
      expect(find.byKey(const ValueKey('mention-cat-all')), findsOneWidget);
      expect(
          t
              .widget<ChatComposerDock>(find.byType(ChatComposerDock))
              .controller
              .text,
          '拼 @');
      expect(native.disposed, isNotEmpty);
      await end(t);
    }, variant: TargetPlatformVariant.only(os));
  }
}
