import 'dart:convert';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/loopback_http.dart';

Widget _wrapGlassApp(
  Widget child, {
  MediaQueryData? mediaQueryOverride,
  ProviderContainer? container,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
  final darkTokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
  final app = LiquidGlassWidgets.wrap(
    theme: GrassBagGlassConfig.themeDataFor(tokens, darkTokens, GrassBagGlassTier.liquid),
    child: GrassBagGlassTierScope(
      tier: GrassBagGlassTier.liquid,
      child: MaterialApp(
        theme: tokens.toMaterialTheme(),
        builder: (context, inner) {
          final mq = mediaQueryOverride ?? MediaQuery.of(context);
          return MediaQuery(
            data: mq,
            child: GlassAccessibilityScope(child: inner ?? const SizedBox.shrink()),
          );
        },
        home: Scaffold(body: child),
      ),
    ),
  );
  if (container != null) {
    return UncontrolledProviderScope(container: container, child: app);
  }
  return ProviderScope(child: app);
}

void main() {
  group('Pillar 1: Chat Send Pipeline, Routable Model & Desktop /root CWD Guard', () {
    test('effectiveActiveModelEntry prioritizes routable provider (deepseek-account) over unconfigured default (deepseek)', () {
      const state = GrassBagAppState(
        activeModelProvider: 'deepseek',
        activeModelId: 'deepseek-chat',
        routableProviders: ['deepseek-account'],
        modelGroups: [
          ModelCatalogGroup(
            id: 'deepseek',
            name: 'DeepSeek API (未配置)',
            routable: false,
            models: [
              ModelCatalogEntry(
                id: 'deepseek-chat',
                name: 'DeepSeek-V3',
                providerId: 'deepseek',
                providerName: 'DeepSeek API',
              ),
            ],
          ),
          ModelCatalogGroup(
            id: 'deepseek-account',
            name: 'DeepSeek 账号',
            routable: true,
            models: [
              ModelCatalogEntry(
                id: 'deepseek-chat',
                name: 'DeepSeek-V3',
                providerId: 'deepseek-account',
                providerName: 'DeepSeek 账号',
              ),
            ],
          ),
        ],
      );

      final resolved = state.effectiveActiveModelEntry;
      expect(resolved, isNotNull);
      expect(resolved!.providerId, 'deepseek-account');
      expect(resolved.id, 'deepseek-chat');
    });

    test('sendPrompt blocks /root/workspace CWD on desktop host, upgrades unroutable provider, and drops disabled preset', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final prevOverrides = HttpOverrides.current;
      HttpOverrides.global = LoopbackHttpOverrides();
      addTearDown(() => HttpOverrides.global = prevOverrides);
      SharedPreferences.setMockInitialValues({});
      GrassBagController.disableAutoAppUpdateCheck = true;

      final createdPayloads = <Map<String, dynamic>>[];
      final promptPayloads = <Map<String, dynamic>>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));

      server.listen((req) async {
        final path = req.uri.path;
        final method = req.method.toUpperCase();
        Future<void> json(int status, Object body) async {
          req.response.statusCode = status;
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode(body));
          await req.response.close();
        }

        if (path == '/gbridge/v1/stream') {
          final ws = await WebSocketTransformer.upgrade(req);
          ws.add(jsonEncode({'type': 'welcome', 'serverVersion': '0.2.1', 'dshVersion': '0.2.2-rc.5', 'seq': 1}));
          ws.listen((_) {}, onError: (_) {});
          return;
        }
        if (path == '/gbridge/v1/connect' && method == 'POST') {
          await json(200, {'ok': true, 'token': 'tok'});
          return;
        }
        final capsPayload = {
          'v': 1,
          'dshVersion': '0.2.2-rc.5',
          'bridgeVersion': '0.2.1',
          'bootId': 'boot-mac',
          'host': {
            'name': 'Mac Studio',
            'platform': 'darwin',
            'arch': 'arm64',
            'isLocalAndroid': false,
          },
          'transport': {
            'wsPath': '/gbridge/v1/stream',
            'coalesceMs': 16,
            'replayCapacity': 100,
          },
          'domains': {
            'chat': {'ok': true, 'features': ['streaming', 'turns']},
            'workspaces': {'ok': true, 'features': ['list']},
            'settings': {'ok': true, 'features': ['models', 'presets']},
          },
          'endpointsCount': 48,
        };
        if (path == '/gbridge/v1/capabilities') {
          await json(200, capsPayload);
          return;
        }
        if (path == '/gbridge/v1/bootstrap') {
          await json(200, {
            'v': 1,
            'capabilities': capsPayload,
            'sessions': const [],
            'workspaces': const [],
            'models': {
              'v': 1,
              'catalog': {
                'default': {'provider': 'deepseek', 'model': 'deepseek-chat'},
                'routableProviders': ['deepseek-account'],
                'groups': [
                  {
                    'id': 'deepseek',
                    'name': 'API',
                    'models': [
                      {'id': 'deepseek-chat', 'name': 'V3'},
                    ],
                  },
                  {
                    'id': 'deepseek-account',
                    'name': 'Account',
                    'models': [
                      {'id': 'deepseek-chat', 'name': 'V3'},
                    ],
                  },
                ],
              },
            },
          });
          return;
        }
        if (path == '/gbridge/v1/sessions' && method == 'POST') {
          final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
          createdPayloads.add(body);
          await json(201, {
            'v': 1,
            'session': {'sessionId': 'sess-new-1'},
          });
          return;
        }
        if (path == '/gbridge/v1/sessions/sess-new-1/messages' && method == 'POST') {
          final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
          promptPayloads.add(body);
          // Match the real /messages envelope, not a generic API health ack.
          await json(200, {'v': 1, 'result': {'accepted': true}});
          return;
        }
        if (path == '/gbridge/v1/presets') {
          await json(200, {
            'v': 1,
            'selectedDefault': 'standard',
            'presets': [
              {'id': 'standard', 'name': '标准模式', 'isDefault': true, 'enabled': true},
              {'id': 'cordis', 'name': 'Cordis', 'isDefault': false, 'enabled': false},
            ],
          });
          return;
        }
        await json(200, {'v': 1, 'ok': true, 'sessions': const [], 'workspaces': const []});
      });

      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      // Let initial SharedPreferences load settle so it does not clobber our added remote host
      await Future<void>.delayed(const Duration(milliseconds: 60));
      final desktopHost = ManagedHost(
        id: 'mac-host',
        isLocal: false,
        name: 'Mac Studio',
        address: 'http://127.0.0.1:${server.port}',
        latency: '2ms',
        token: 'tok',
        online: true,
        bridged: true,
      );
      ctrl.state = ctrl.state.copyWith(
        hosts: [
          ctrl.state.localHost,
          desktopHost,
        ],
      );
      await ctrl.switchHost('mac-host', savePreviousContext: false);
      for (var i = 0; i < 50 && ctrl.state.connectionPhase != ConnectionPhase.connected; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 30));
      }

      // Seed tricky broken combination: stale Android `/root/workspace`, disabled `cordis` preset,
      // and unroutable `deepseek` provider while `deepseek-account` IS routable!
      ctrl.state = ctrl.state.copyWith(
        connectionPhase: ConnectionPhase.connected,
        clearActiveSession: true,
        activeWorkspace: '/root/workspace',
        workspaces: const [
          WorkspaceItem(id: 'ws-root', name: 'workspace', path: '/root/workspace', explicit: false),
        ],
        activePresetId: 'cordis',
        presets: const [
          PresetOption(id: 'standard', name: '标准模式', desc: '', isDefault: true, enabled: true),
          PresetOption(id: 'cordis', name: 'Cordis', desc: '', enabled: false),
        ],
        activeModelProvider: 'deepseek',
        activeModelId: 'deepseek-chat',
        routableProviders: const ['deepseek-account'],
        modelGroups: const [
          ModelCatalogGroup(
            id: 'deepseek',
            name: 'API',
            routable: false,
            models: [
              ModelCatalogEntry(id: 'deepseek-chat', name: 'V3', providerId: 'deepseek', providerName: 'API'),
            ],
          ),
          ModelCatalogGroup(
            id: 'deepseek-account',
            name: 'Account',
            routable: true,
            models: [
              ModelCatalogEntry(id: 'deepseek-chat', name: 'V3', providerId: 'deepseek-account', providerName: 'Account'),
            ],
          ),
        ],
      );

      final ok = await ctrl.sendPrompt('测试发送不报错');
      expect(ok, isTrue);
      expect(createdPayloads, hasLength(1));
      final createReq = createdPayloads.single;
      // 1) Stale Android `/root/workspace` MUST NOT be sent to macOS desktop host!
      expect(createReq['cwd'], isNull);
      // 2) Disabled `cordis` preset automatically falls back to live `standard`!
      expect(createReq['presetId'] ?? createReq['agentPreset'], 'standard');
      // 3) Unroutable `deepseek` automatically upgrades to routable `deepseek-account`!
      expect(createReq['provider'], 'deepseek-account');
      expect(createReq['model'], 'deepseek-chat');
      expect(promptPayloads, hasLength(1));
    });
  });

  group('Pillar 2: Long-Press Zero Keyboard Collapse, Wide-Row Finger Anchor & Selection Toolbar Flip', () {
    testWidgets('Long-pressing GrassBagGlassLongPressTrigger NEVER steals FocusNode from focused TextField', (tester) async {
      final focusNode = FocusNode();
      addTearDown(focusNode.dispose);
      final textCtrl = TextEditingController(text: '正在输入草稿');
      addTearDown(textCtrl.dispose);

      await tester.pumpWidget(
        _wrapGlassApp(
          Column(
            children: [
              TextField(controller: textCtrl, focusNode: focusNode),
              const SizedBox(height: 16),
              GrassBagGlassLongPressTrigger(
                key: const ValueKey('test-lp-btn'),
                tier: GrassBagGlassTier.liquid,
                holdDuration: const Duration(milliseconds: 240),
                liftedBuilder: (_) => const SizedBox(width: 48, height: 48),
                menuBuilder: (_) => GrassBagLongPressMenuSpec(
                  items: [
                    GrassBagContextMenuItem(
                      label: '插话引导',
                      icon: CupertinoIcons.arrow_turn_down_right,
                      onTap: () {},
                    ),
                  ],
                ),
                child: const SizedBox(width: 48, height: 48, child: Center(child: Text('发送'))),
              ),
            ],
          ),
        ),
      );

      focusNode.requestFocus();
      await tester.pump();
      expect(focusNode.hasFocus, isTrue);

      final btnCenter = tester.getCenter(find.byKey(const ValueKey('test-lp-btn')));
      final gesture = await tester.startGesture(btnCenter);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 100));

      // Menu opened AND TextField STILL holds focus (keyboard never collapses!)
      expect(find.text('插话引导'), findsOneWidget);
      expect(focusNode.hasFocus, isTrue);

      await gesture.up();
      await tester.pumpAndSettle();
      expect(focusNode.hasFocus, isTrue);
    });

    testWidgets('Wide row long-press anchors context menu horizontally under finger X coordinate', (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        _wrapGlassApp(
          Center(
            child: GrassBagGlassLongPressTrigger(
              key: const ValueKey('wide-session-row'),
              tier: GrassBagGlassTier.liquid,
              holdDuration: const Duration(milliseconds: 220),
              menuBuilder: (_) => GrassBagLongPressMenuSpec(
                menuWidth: 220,
                items: [
                  GrassBagContextMenuItem(
                    label: '置顶会话',
                    icon: CupertinoIcons.pin,
                    onTap: () {},
                  ),
                ],
              ),
              child: const SizedBox(
                width: 390,
                height: 54,
                child: ColoredBox(color: Colors.transparent),
              ),
            ),
          ),
        ),
      );

      final rowRect = tester.getRect(find.byKey(const ValueKey('wide-session-row')));
      final rightThumbPos = Offset(rowRect.right - 32.0, rowRect.center.dy);
      final gesture = await tester.startGesture(rightThumbPos);
      await tester.pump(const Duration(milliseconds: 280));
      await tester.pumpAndSettle();

      final menuItemRect = tester.getRect(find.text('置顶会话'));
      // Menu item sits on the right half under the user's thumb (not yanked to left edge x=15)!
      expect(menuItemRect.left, greaterThan(170.0));
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('Selection toolbar with primaryAnchor at y=58 (under 54dp status bar) renders below secondaryAnchor', (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final selCtrl = TextEditingController(text: '第一行顶部状态栏下方的长文本内容用于测试划词菜单避让');
      addTearDown(selCtrl.dispose);
      final selFocus = FocusNode();
      addTearDown(selFocus.dispose);

      await tester.pumpWidget(
        _wrapGlassApp(
          mediaQueryOverride: const MediaQueryData(
            size: Size(390, 844),
            padding: EdgeInsets.only(top: 54, bottom: 34),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 58, left: 16, right: 16),
            child: TextField(
              controller: selCtrl,
              focusNode: selFocus,
              contextMenuBuilder: buildGrassBagEditableContextMenu,
            ),
          ),
        ),
      );

      await tester.longPress(find.byType(TextField));
      await tester.pumpAndSettle();

      final pasteOrSelectAll = find.text('全选').evaluate().isNotEmpty
          ? find.text('全选')
          : find.text('粘贴');
      if (pasteOrSelectAll.evaluate().isNotEmpty) {
        final toolbarTop = tester.getRect(pasteOrSelectAll.first).top;
        // Toolbar MUST NEVER overlap the 54dp OS status bar!
        expect(toolbarTop, greaterThanOrEqualTo(54.0 + 10.0));
      }
    });
  });

  group('Pillar 3 & 4: Kyant Liquid Glass Composer Quality & Manual Touch Tooltips', () {
    test('Theme configures TooltipTriggerMode.manual so touch holds never pop misaligned hover tooltips', () {
      final theme = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme();
      expect(theme.tooltipTheme.triggerMode, TooltipTriggerMode.manual);
    });

    testWidgets('Hero composer-pill uses GlassQuality.premium (useCardQuality: false) without blotchy interactiveGlow', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final ctrl = TextEditingController();
      addTearDown(ctrl.dispose);
      final focus = FocusNode();
      addTearDown(focus.dispose);

      await tester.pumpWidget(
        _wrapGlassApp(
          Align(
            alignment: Alignment.bottomCenter,
            child: ChatComposerDock(
              controller: ctrl,
              focusNode: focus,
              onOpenTerminal: () {},
            ),
          ),
        ),
      );
      await tester.pump();

      final composerGlass = tester.widget<GrassBagGlass>(
        find.byKey(const ValueKey('composer-pill')),
      );
      expect(composerGlass.useCardQuality, isFalse);
      expect(composerGlass.interactiveGlow, isFalse);
    });
  });
}
