import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:grassbag/ui/settings/dsh_dynamic_sections.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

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

Future<HttpServer> _startMockGbridgeServer({
  required List<Map<String, dynamic>> modelGroupsJson,
  List<String> routableProviders = const ['deepseek'],
  void Function(Map<String, dynamic> body)? onModelPatch,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    final path = req.uri.path;
    if (path == '/gbridge/v1/stream') {
      final ws = await WebSocketTransformer.upgrade(req);
      ws.add(jsonEncode({
        'type': 'welcome',
        'serverVersion': '0.2.0',
        'dshVersion': '0.2.2-rc.5',
        'seq': 1,
      }));
      ws.listen((_) {}, onError: (_) {});
      return;
    }
    if (path == '/gbridge/v1/capabilities') {
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'v': 1,
          'bridgeVersion': '0.2.0',
          'dshVersion': '0.2.2-rc.5',
          'bootId': 'boot-ux-test',
          'host': {'name': 'MockHost', 'platform': 'darwin', 'arch': 'arm64'},
          'transport': {'wsPath': '/gbridge/v1/stream'},
          'domains': {
            'chat': {'ok': true},
            'models': {'ok': true},
            'settings': {'ok': true},
          },
          'endpointsCount': 40,
        }));
      await req.response.close();
      return;
    }
    if (path == '/gbridge/v1/models') {
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({
          'v': 1,
          'routableProviders': routableProviders,
          'groups': modelGroupsJson,
        }));
      await req.response.close();
      return;
    }
    if (path == '/gbridge/v1/models/active' || path.startsWith('/gbridge/v1/settings')) {
      try {
        final rawBody = await utf8.decoder.bind(req).join();
        if (rawBody.trim().isNotEmpty && onModelPatch != null) {
          final parsed = jsonDecode(rawBody);
          if (parsed is Map<String, dynamic>) onModelPatch(parsed);
        }
      } catch (_) {}
      try {
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'v': 1, 'ok': true}));
        await req.response.close();
      } catch (_) {}
      return;
    }
    try {
      req.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(jsonEncode({'v': 1, 'ok': true, 'sessions': [], 'workspaces': []}));
      await req.response.close();
    } catch (_) {}
  });
  return server;
}

class _PresetRecorder extends GrassBagController {
  final selected = <String>[];
  final details = <String>[];

  @override
  Future<void> setPreset(String presetId, {bool alsoSetDefault = true}) async {
    selected.add(presetId);
  }

  @override
  Future<PresetDetail?> readPresetDetail(String presetId) async {
    details.add(presetId);
    return null;
  }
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

  group('Enter-to-Send, Composer Ergonomics & App-Wide UX Overhaul', () {
    test('enterToSend follows platform defaults, overrides persist, and config JSON roundtrips cleanly', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      // Default platform in Flutter widget/unit tests is Android -> mobile default is false.
      expect(container.read(appProvider).enterToSendOverride, isNull);
      expect(container.read(appProvider).enterToSend, isFalse);
      expect(container.read(appProvider).codeBlockWrap, isFalse);

      // Desktop platform defaults to Enter-to-send = true when not explicitly overridden.
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        expect(container.read(appProvider).enterToSend, isTrue);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }

      // Explicit user overrides persist & roundtrip through exportConfigJson / importConfigJson.
      ctrl.setEnterToSend(true, persistImmediately: true);
      ctrl.setCodeBlockWrap(true, persistImmediately: true);
      expect(container.read(appProvider).enterToSendOverride, isTrue);
      expect(container.read(appProvider).enterToSend, isTrue);
      expect(container.read(appProvider).codeBlockWrap, isTrue);

      final exported = ctrl.exportConfigJson();
      final decoded = jsonDecode(exported) as Map<String, dynamic>;
      final prefs = decoded['prefs'] as Map<String, dynamic>;
      expect(prefs['enterToSend'], isTrue);
      expect(prefs['codeBlockWrap'], isTrue);

      // Flip locally, then re-import exported JSON -> values restore cleanly!
      ctrl.setEnterToSend(false, persistImmediately: true);
      ctrl.setCodeBlockWrap(false, persistImmediately: true);
      expect(container.read(appProvider).enterToSend, isFalse);
      expect(container.read(appProvider).codeBlockWrap, isFalse);

      expect(ctrl.importConfigJson(exported), isTrue);
      expect(container.read(appProvider).enterToSend, isTrue);
      expect(container.read(appProvider).codeBlockWrap, isTrue);

      // Settings search aliases expose new keywords under general section.
      final generalAliases = kSettingsSearchAliases[SettingsSection.general] ?? '';
      expect(generalAliases, contains('回车'));
      expect(generalAliases, contains('代码块'));
      expect(generalAliases, contains('enter'));
    });

    testWidgets('DshGeneralSettingsView exposes and toggles enterToSend, busyEnterMode & codeBlockWrap', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _wrapTestApp(
          const SingleChildScrollView(child: DshGeneralSettingsView()),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('输入与对话交互'), findsOneWidget);
      expect(find.text('回车发送消息'), findsOneWidget);
      expect(find.text('生成中发送方式'), findsOneWidget);
      expect(find.text('代码块默认自动换行'), findsOneWidget);

      final enterSwitch = find.byKey(const ValueKey('setting-enter-to-send-switch'));
      final wrapSwitch = find.byKey(const ValueKey('setting-code-block-wrap-switch'));
      final busySeg = find.byKey(const ValueKey('setting-busy-enter-mode-seg'));
      expect(enterSwitch, findsOneWidget);
      expect(wrapSwitch, findsOneWidget);
      expect(busySeg, findsOneWidget);

      expect(container.read(appProvider).enterToSend, isFalse);
      await tester.ensureVisible(enterSwitch);
      await tester.tap(enterSwitch);
      await tester.pumpAndSettle();
      expect(container.read(appProvider).enterToSend, isTrue);
      expect(find.textContaining('按回车直接发送'), findsOneWidget);

      expect(container.read(appProvider).codeBlockWrap, isFalse);
      await tester.ensureVisible(wrapSwitch);
      await tester.tap(wrapSwitch);
      await tester.pumpAndSettle();
      expect(container.read(appProvider).codeBlockWrap, isTrue);
    });

    testWidgets('ChatComposerDock honors enterToSend for soft IME TextInputAction and hardware Enter vs Shift+Enter', (tester) async {
      tester.view.physicalSize = const Size(420, 840);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      const offlineRemote = ManagedHost(
        id: 'rem-enter-test',
        name: '测试远程主机',
        address: 'http://192.168.1.88:8767',
        isLocal: false,
        online: false,
        bridged: false,
        latency: '--',
      );
      ctrl.state = container.read(appProvider).copyWith(
            activeHostId: offlineRemote.id,
            hosts: [container.read(appProvider).localHost, offlineRemote],
            connectionPhase: ConnectionPhase.disconnected,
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

      // 1. enterToSend == false: TextInputAction is newline, bare hardware Enter does NOT submit!
      var tf = tester.widget<TextField>(find.byType(TextField));
      expect(tf.textInputAction, TextInputAction.newline);

      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.enterText(find.byType(TextField), '测试换行模式');
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byKey(const ValueKey('composer-offline-unsent-strip')), findsNothing);

      // 2. Enable enterToSend -> TextInputAction switches to send!
      ctrl.setEnterToSend(true);
      await tester.pumpAndSettle();
      tf = tester.widget<TextField>(find.byType(TextField));
      expect(tf.textInputAction, TextInputAction.send);

      // Shift+Enter MUST NOT submit even when enterToSend == true!
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byKey(const ValueKey('composer-offline-unsent-strip')), findsNothing);

      // Soft keyboard Send action (`TextInputAction.send`) submits cleanly (saves offline unsent draft strip)!
      await tester.testTextInput.receiveAction(TextInputAction.send);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('composer-offline-unsent-strip')), findsOneWidget);

      // Flush debounced draft timers before teardown.
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('ChatComposerDock long-draft expand editor, clear+quote 1-tap undo, and direct effort chip cycle', (tester) async {
      await HttpOverrides.runWithHttpOverrides(() async {
        GrassBagController.allowLoopbackRemoteForTest = true;
        tester.view.physicalSize = const Size(420, 840);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late final HttpServer server;
        await tester.runAsync(() async {
          server = await _startMockGbridgeServer(
            modelGroupsJson: const [
              {
                'id': 'deepseek',
                'name': 'DeepSeek',
                'routable': true,
                'models': [
                  {
                    'id': 'deepseek-reasoner',
                    'name': 'DeepSeek Reasoner',
                    'provider': 'deepseek',
                    'providerName': 'DeepSeek',
                    'reasoning': {
                      'defaultEffort': 'medium',
                      'efforts': [
                        {'id': 'low', 'name': 'Low'},
                        {'id': 'medium', 'name': 'Medium'},
                        {'id': 'high', 'name': 'High'},
                      ],
                    },
                  },
                ],
              },
            ],
          );
        });
        addTearDown(() async => tester.runAsync(() => server.close(force: true)));

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);

        await tester.runAsync(() async {
          final host = ctrl.addRemoteHost(
            'http://127.0.0.1:${server.port}',
            name: 'EffortMock',
            autoProbe: false,
            silent: true,
          )!;
          await ctrl.switchHost(host.id, awaitConnect: true, announce: false);
          for (var i = 0; i < 20 && ctrl.state.connectionPhase != ConnectionPhase.connected; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
        });

        ctrl.state = container.read(appProvider).copyWith(
              connectionPhase: ConnectionPhase.connected,
              modelGroups: const [
                ModelCatalogGroup(
                  id: 'deepseek',
                  name: 'DeepSeek',
                  routable: true,
                  models: [
                    ModelCatalogEntry(
                      id: 'deepseek-reasoner',
                      providerId: 'deepseek',
                      providerName: 'DeepSeek',
                      name: 'DeepSeek Reasoner',
                      defaultEffort: 'medium',
                      efforts: [
                        ModelEffortOption(id: 'low', name: 'Low'),
                        ModelEffortOption(id: 'medium', name: 'Medium'),
                        ModelEffortOption(id: 'high', name: 'High'),
                      ],
                    ),
                  ],
                ),
              ],
              routableProviders: const ['deepseek'],
              activeModelProvider: 'deepseek',
              activeModelId: 'deepseek-reasoner',
              modelName: 'DeepSeek Reasoner',
              modelShort: 'DS-R',
              modelEffort: '中',
              modelEffortId: 'medium',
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

        // 1. Anti-mis-tap Thinking Effort picker on composer-effort-chip:
        //    - Horizontal brush across the chip NEVER silently mutates effort!
        //    - 1st tap opens explicit '选择思考深度' menu WITHOUT mutating effort yet!
        //    - 2nd tap on '高' inside the menu updates effort to 'high'!
        final effortChip = find.byKey(const ValueKey('composer-effort-chip'));
        expect(effortChip, findsOneWidget);
        await tester.drag(effortChip, const Offset(36, 0));
        await tester.pumpAndSettle();
        expect(container.read(appProvider).modelEffortId, 'medium');

        await tester.tap(effortChip);
        await tester.pumpAndSettle();
        expect(container.read(appProvider).modelEffortId, 'medium');
        expect(find.text('选择思考深度'), findsOneWidget);
        expect(find.text('选择模型'), findsNothing);

        await tester.tap(find.text('高').last);
        for (var i = 0; i < 20 && container.read(appProvider).modelEffortId != 'high'; i++) {
          await tester.pump(const Duration(milliseconds: 20));
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        }
        await tester.pumpAndSettle();
        expect(container.read(appProvider).modelEffortId, 'high');
        expect(container.read(appProvider).modelEffort, '高');

        // 2. Multi-line draft surfaces composer-expand-editor-btn and syncs edits in fullscreen sheet!
        expect(find.byKey(const ValueKey('composer-expand-editor-btn')), findsNothing);
        textCtrl.text = '第一行内容\n第二行内容\n第三行内容';
        await tester.pumpAndSettle();
        final expandBtn = find.byKey(const ValueKey('composer-expand-editor-btn'));
        expect(expandBtn, findsOneWidget);

        await tester.tap(expandBtn);
        await tester.pumpAndSettle();
        expect(find.text('长文编辑'), findsOneWidget);
        expect(find.text('收起'), findsOneWidget);
        await tester.tap(find.text('收起'));
        await tester.pumpAndSettle();
        expect(find.text('长文编辑'), findsNothing);

        // 3. Add Quote card, long-press Send orb -> "清空当前草稿" clears BOTH text and quote,
        //    then 1-tap Undo restores BOTH text and quote card!
        ctrl.insertComposerQuote('保留这段重要引用上下文', showFeedbackToast: false);
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('composer-quote-card')), findsOneWidget);

        final sendOrb = find.byKey(const ValueKey('composer-action-btn'));
        expect(sendOrb, findsOneWidget);
        await tester.longPress(sendOrb);
        await tester.pumpAndSettle();
        expect(find.text('发送选项'), findsOneWidget);
        expect(find.text('回车发送：已关闭'), findsOneWidget);
        expect(find.text('清空当前草稿'), findsOneWidget);
        await tester.tap(find.text('清空当前草稿'));
        await tester.pumpAndSettle();

        expect(textCtrl.text, isEmpty);
        expect(find.byKey(const ValueKey('composer-quote-card')), findsNothing);
        expect(find.byKey(const ValueKey('composer-clear-undo-strip')), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('composer-clear-undo-btn')));
        await tester.pumpAndSettle();
        expect(textCtrl.text, '第一行内容\n第二行内容\n第三行内容');
        expect(find.byKey(const ValueKey('composer-quote-card')), findsOneWidget);
        expect(find.byKey(const ValueKey('composer-clear-undo-strip')), findsNothing);

        // Flush undo/toast/HTTP timers cleanly.
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(seconds: 32));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      }, LoopbackHttpOverrides());
    });

    testWidgets('TurnView keeps Copy & Quote on tool-ending turns with intermediate prose and live-syncs codeBlockWrap', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      String? quotedPayload;

      const toolEndingTurn = NormalizedTurn(
        turnId: 'turn-tool-ending-prose',
        stableKey: 'turn-tool-ending-prose',
        status: 'completed',
        userMessage: NormalizedUserMessage(id: 'u-te-1', text: '检查并执行修复'),
        steps: [
          ReasoningStep(
            id: 'narration-1',
            role: 'prose',
            text: '已定位到状态更新遗漏，下面开始应用补丁。',
            collapsedPreview: '已定位到状态更新遗漏，下面开始应用补丁。',
          ),
          ToolStep(
            callId: 'c-te-1',
            name: 'edit_file',
            title: 'edit_file · app_state.dart',
            status: 'ok',
            summary: '+12 -2',
          ),
        ],
        assistantText: '',
      );

      const codeTurn = NormalizedTurn(
        turnId: 'turn-code-wrap',
        stableKey: 'turn-code-wrap',
        status: 'completed',
        userMessage: NormalizedUserMessage(id: 'u-cw-1', text: '给一段示例命令'),
        assistantText:
            '```bash\nflutter test test/composer_and_ux_overhaul_test.dart --reporter=expanded --concurrency=4\n```',
      );

      await tester.pumpWidget(
        _wrapTestApp(
          SingleChildScrollView(
            child: Column(
              children: [
                TurnView(
                  turn: toolEndingTurn,
                  onOpenTerminal: () {},
                  onQuoteExcerpt: (txt) => quotedPayload = txt,
                ),
                TurnView(
                  turn: codeTurn,
                  onOpenTerminal: () {},
                ),
              ],
            ),
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      // 1. Even though toolEndingTurn.assistantText is empty, intermediate prose keeps Copy & Quote!
      final quoteFinder = find.descendant(
        of: find.byWidgetPredicate((w) => w is TurnView && w.turn.turnId == 'turn-tool-ending-prose'),
        matching: find.bySemanticsLabel('引用'),
      );
      expect(quoteFinder, findsOneWidget);
      await tester.tap(quoteFinder);
      await tester.pump();
      expect(quotedPayload, '已定位到状态更新遗漏，下面开始应用补丁。');

      // 2. Code block respects global codeBlockWrap live: default false -> horizontal scroll present;
      //    toggling codeBlockWrap = true switches softWrap = true without horizontal scroll!
      final codeTurnFinder = find.byWidgetPredicate(
        (w) => w is TurnView && w.turn.turnId == 'turn-code-wrap',
      );
      int countHorizontalScrolls() => tester
          .widgetList<SingleChildScrollView>(
            find.descendant(of: codeTurnFinder, matching: find.byType(SingleChildScrollView)),
          )
          .where((s) => s.scrollDirection == Axis.horizontal)
          .length;

      expect(countHorizontalScrolls(), greaterThan(0));
      container.read(appProvider.notifier).setCodeBlockWrap(true);
      await tester.pumpAndSettle();
      expect(countHorizontalScrolls(), 0);

      // Flush quote toast timer cleanly.
      await tester.pump(const Duration(seconds: 4));
    });

    testWidgets('SessionsSidebar enters multi-select from action menu and inline 完成 restores collapsed groups', (tester) async {
      tester.view.physicalSize = const Size(360, 820);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = container.read(appProvider).copyWith(
            connectionPhase: ConnectionPhase.connected,
            hosts: [
              container.read(appProvider).localHost.copyWith(online: true, bridged: true),
            ],
            sessionGroupMode: SessionGroupMode.workspace,
            workspaces: const [
              WorkspaceItem(id: 'ws-a', name: 'AlphaProj', path: '/tmp/alpha', explicit: true),
              WorkspaceItem(id: 'ws-b', name: 'BetaProj', path: '/tmp/beta', explicit: true),
            ],
            sessions: const [
              ChatSessionItem(
                id: 's-alpha-1',
                title: 'Alpha 会话一',
                group: '今天',
                workspaceId: 'ws-a',
                workspaceName: 'AlphaProj',
                cwd: '/tmp/alpha',
              ),
              ChatSessionItem(
                id: 's-beta-1',
                title: 'Beta 会话一',
                group: '今天',
                workspaceId: 'ws-b',
                workspaceName: 'BetaProj',
                cwd: '/tmp/beta',
              ),
            ],
          );

      await tester.pumpWidget(
        _wrapTestApp(
          SizedBox(
            width: 320,
            child: SessionsSidebar(
              isTabletDocked: true,
              onOpenTerminal: () {},
              onOpenFeatures: () {},
              onOpenSettings: () {},
              onOpenHostsSettings: () {},
            ),
          ),
          container: container,
        ),
      );
      await tester.pumpAndSettle();

      // Collapse BetaProj group first so Beta 会话一 is hidden.
      expect(find.text('Beta 会话一'), findsOneWidget);
      await tester.tap(find.text('BetaProj'));
      await tester.pumpAndSettle();
      expect(find.text('Beta 会话一'), findsNothing);

      // Long-press Alpha 会话一 to open session menu -> tap "多选批量管理"!
      await tester.longPress(find.text('Alpha 会话一'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('多选批量管理'), findsOneWidget);

      await tester.tap(find.text('多选批量管理'));
      await tester.pumpAndSettle();

      // Multi-select expands collapsed groups and displays inline "完成" cancel pill!
      expect(find.text('Beta 会话一'), findsOneWidget);
      final cancelBtn = find.byKey(const ValueKey('drawer-multiselect-cancel-btn'));
      expect(cancelBtn, findsOneWidget);

      // Tap "完成" -> exits multi-select AND restores collapsed BetaProj group!
      await tester.tap(cancelBtn);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('drawer-multiselect-cancel-btn')), findsNothing);
      expect(find.text('Beta 会话一'), findsNothing);
    });

    for (final brightness in Brightness.values) {
      testWidgets('role picker: one tonal selection, aligned details and keyboard access ($brightness)',
          (tester) async {
        tester.view.physicalSize = brightness == Brightness.light
            ? const Size(390, 844)
            : const Size(412, 915);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final ctrl = _PresetRecorder();
        final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
        addTearDown(container.dispose);
        ctrl.state = container.read(appProvider).copyWith(
          activePresetId: 'standard',
          presets: const [
            PresetOption(id: 'standard', name: '标准助手', desc: '日常任务'),
            PresetOption(id: 'minimal', name: '极简轻量', desc: '简洁回复'),
          ],
        );
        await tester.pumpWidget(_wrapTestApp(
          Consumer(builder: (context, ref, _) => TextButton(
            onPressed: () => showPresetSheet(context, ref),
            child: const Text('打开预设'),
          )),
          container: container,
          brightness: brightness,
        ));
        await tester.tap(find.text('打开预设'));
        await tester.pumpAndSettle();
        expect(find.byIcon(CupertinoIcons.checkmark_circle_fill), findsNothing);
        expect(find.byKey(const ValueKey('opt-idle')), findsNothing);
        final info = find.byIcon(CupertinoIcons.info_circle);
        expect(info, findsNWidgets(2));
        expect(tester.getCenter(info.first).dx, tester.getCenter(info.last).dx);
        expect(tester.getSemantics(info.first), isSemantics(isButton: true, hasTapAction: true));
        final title = find.text('标准助手');
        final other = find.text('极简轻量');
        expect(tester.getSemantics(title),
            isSemantics(isSelected: true, isButton: true, hasTapAction: true));
        expect(tester.getSemantics(other), isSemantics(isSelected: false));
        final focus = Focus.of(tester.element(other));
        focus.requestFocus();
        await tester.pumpAndSettle();
        expect(focus.hasPrimaryFocus, isTrue);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(find.text('角色预设'), findsNothing);
        expect(ctrl.selected, ['minimal']);

        await tester.tap(find.text('打开预设'));
        await tester.pumpAndSettle();
        await tester.tap(info.first);
        await tester.pumpAndSettle();
        expect(ctrl.details, ['standard']);
        expect(ctrl.selected, ['minimal']);

        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('offline role details can open before the DSH connection is ready', (tester) async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = container.read(appProvider).copyWith(
        activePresetId: 'standard',
        presets: const [PresetOption(id: 'standard', name: '标准助手', desc: '日常任务')],
      );
      await tester.pumpWidget(_wrapTestApp(
        Consumer(builder: (context, ref, _) => TextButton(
          onPressed: () => showPresetSheet(context, ref),
          child: const Text('打开预设'),
        )),
        container: container,
      ));
      await tester.tap(find.text('打开预设'));
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(CupertinoIcons.info_circle));
      await tester.pumpAndSettle();
      expect(find.text('预设 ID：standard'), findsOneWidget);
      expect(container.read(appProvider).activePresetId, 'standard');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 12));
    });

    testWidgets('showModelSheet surfaces 最近使用 recent models strip and selects top search match on Enter', (tester) async {
      await HttpOverrides.runWithHttpOverrides(() async {
        GrassBagController.allowLoopbackRemoteForTest = true;

        tester.view.physicalSize = const Size(420, 840);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        late final HttpServer server;
        await tester.runAsync(() async {
          server = await _startMockGbridgeServer(modelGroupsJson: const []);
        });
        addTearDown(() async => tester.runAsync(() => server.close(force: true)));

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);

        await tester.runAsync(() async {
          final host = ctrl.addRemoteHost(
            'http://127.0.0.1:${server.port}',
            name: 'ModelSheetMock',
            autoProbe: false,
            silent: true,
          )!;
          await ctrl.switchHost(host.id, awaitConnect: true, announce: false);
          for (var i = 0; i < 20 && ctrl.state.connectionPhase != ConnectionPhase.connected; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
        });

        ctrl.state = container.read(appProvider).copyWith(
              connectionPhase: ConnectionPhase.connected,
              modelGroups: const [
                ModelCatalogGroup(
                  id: 'deepseek',
                  name: 'DeepSeek',
                  routable: true,
                  models: [
                    ModelCatalogEntry(id: 'deepseek-chat', providerId: 'deepseek', providerName: 'DeepSeek', name: 'DeepSeek Chat'),
                    ModelCatalogEntry(id: 'deepseek-reasoner', providerId: 'deepseek', providerName: 'DeepSeek', name: 'DeepSeek Reasoner'),
                    ModelCatalogEntry(id: 'deepseek-coder', providerId: 'deepseek', providerName: 'DeepSeek', name: 'DeepSeek Coder'),
                  ],
                ),
                ModelCatalogGroup(
                  id: 'openai',
                  name: 'OpenAI',
                  routable: true,
                  models: [
                    ModelCatalogEntry(id: 'gpt-5', providerId: 'openai', providerName: 'OpenAI', name: 'GPT-5'),
                    ModelCatalogEntry(id: 'gpt-5-mini', providerId: 'openai', providerName: 'OpenAI', name: 'GPT-5 Mini'),
                    ModelCatalogEntry(id: 'o3', providerId: 'openai', providerName: 'OpenAI', name: 'o3'),
                    ModelCatalogEntry(id: 'o4-mini', providerId: 'openai', providerName: 'OpenAI', name: 'o4-mini'),
                  ],
                ),
              ],
              routableProviders: const ['deepseek', 'openai'],
              activeModelProvider: 'deepseek',
              activeModelId: 'deepseek-chat',
              modelName: 'DeepSeek Chat',
              recentModelKeys: const ['openai::gpt-5', 'deepseek::deepseek-reasoner'],
            );

        await tester.pumpWidget(
          _wrapTestApp(
            Consumer(
              builder: (context, ref, _) => Center(
                child: ElevatedButton(
                  onPressed: () => showModelSheet(context, ref),
                  child: const Text('打开模型'),
                ),
              ),
            ),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('打开模型'));
        await tester.pumpAndSettle();

        // 1. Recent models strip renders with recent entries!
        expect(find.text('最近使用'), findsOneWidget);
        expect(find.text('GPT-5'), findsWidgets);

        // 2. Searching 'o4-mini' and pressing Enter (TextInputAction.search) selects the top match and closes the sheet!
        final searchField = find.byType(CupertinoTextField);
        expect(searchField, findsOneWidget);
        await tester.enterText(searchField, 'o4-mini');
        await tester.pumpAndSettle();
        await tester.testTextInput.receiveAction(TextInputAction.search);
        for (var i = 0; i < 20 && container.read(appProvider).activeModelId != 'o4-mini'; i++) {
          await tester.pump(const Duration(milliseconds: 20));
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        }
        await tester.pumpAndSettle();

        expect(container.read(appProvider).activeModelId, 'o4-mini');
        expect(container.read(appProvider).activeModelProvider, 'openai');
        expect(find.text('选择模型'), findsNothing);

        // Flush model switch toast & HTTP timers cleanly.
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(seconds: 32));
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      }, LoopbackHttpOverrides());
    });
  });
}
