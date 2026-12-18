import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/chat_empty_state.dart';
import 'package:grassbag/ui/chat/composer_bar.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

String? _findCupertinoIconsFontPath() {
  final home = Platform.environment['HOME'] ?? '';
  final direct = '$home/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf';
  if (File(direct).existsSync()) return direct;
  final pubCacheDir = Directory('$home/.pub-cache/hosted/pub.dev');
  if (pubCacheDir.existsSync()) {
    for (final entry in pubCacheDir.listSync()) {
      if (entry is Directory && entry.path.contains('cupertino_icons-')) {
        final candidate = '${entry.path}/assets/CupertinoIcons.ttf';
        if (File(candidate).existsSync()) return candidate;
      }
    }
  }
  return null;
}

Future<void> _loadRealFontsForScreenshots() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;
  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        final bytes = await f.readAsBytes();
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
        added = true;
      }
    }
    if (added) await loader.load();
  }

  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', ['/System/Library/Fonts/Hiragino Sans GB.ttc']);
  await tryLoad('ArialUnicode', ['/System/Library/Fonts/Supplemental/Arial Unicode.ttf']);
  await tryLoad('FlutterTest', ['/System/Library/Fonts/Hiragino Sans GB.ttc']);
  await tryLoad('SFMono', ['/System/Library/Fonts/SFNSMono.ttf']);
  await tryLoad('monospace', ['/System/Library/Fonts/SFNSMono.ttf']);
  await tryLoad('Roboto', ['/System/Library/Fonts/Hiragino Sans GB.ttc']);
  final cupertinoPath = _findCupertinoIconsFontPath();
  if (cupertinoPath != null) {
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoPath]);
  }
}

Future<void> _maybeSaveScreenshot(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String filename,
) async {
  final dir = Platform.environment['GB_SCREENSHOT_DIR'];
  if (dir == null || dir.trim().isEmpty) return;
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final outDir = Directory(dir);
    if (!outDir.existsSync()) outDir.createSync(recursive: true);
    final file = File('${outDir.path}/$filename');
    await file.writeAsBytes(data.buffer.asUint8List());
  });
}

void _configurePhoneViewport(
  WidgetTester tester, {
  Size size = const Size(390, 844),
  FakeViewPadding viewInsets = FakeViewPadding.zero,
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.viewInsets = viewInsets;
  addTearDown(tester.view.reset);
}

Widget _wrapTestApp(
  Widget home, {
  required ProviderContainer container,
  required GlobalKey boundaryKey,
  Brightness brightness = Brightness.light,
  GrassBagGlassTier glassTier = GrassBagGlassTier.frosted,
  bool disableAnimations = false,
}) {
  final captureRealFonts = (Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty;
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  final theme = captureRealFonts
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
          primaryTextTheme: baseTheme.primaryTextTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
        )
      : baseTheme;
  return UncontrolledProviderScope(
    container: container,
    child: RepaintBoundary(
      key: boundaryKey,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        builder: (context, child) {
          Widget body = GlassAccessibilityScope(
            child: GrassBagGlassTierScope(
              tier: glassTier,
              child: GrassBagGlobalToastHost(
                child: child ?? const SizedBox.shrink(),
              ),
            ),
          );
          if (captureRealFonts) {
            body = DefaultTextStyle.merge(
              style: const TextStyle(
                fontFamily: 'HiraginoSansGB',
                fontFamilyFallback: ['SFPro', 'ArialUnicode'],
              ),
              child: body,
            );
          }
          if (disableAnimations) {
            body = MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: body,
            );
          }
          return body;
        },
        home: home,
      ),
    ),
  );
}

GrassBagAppState _seedFlagshipState(
  GrassBagAppState base, {
  GrassBagGlassTier glassTier = GrassBagGlassTier.frosted,
  bool withActiveDraft = true,
  bool withSessions = true,
  String? activeSessionId,
}) {
  final now = DateTime.now().millisecondsSinceEpoch;
  const host = ManagedHost(
    id: 'host-mac-studio',
    isLocal: false,
    name: 'Mac Studio',
    address: 'https://mac-studio.local:8767',
    latency: '14ms',
    online: true,
    bridged: true,
    token: 'test-token',
  );
  const wsMain = WorkspaceItem(
    id: 'ws-grassbag',
    name: 'grassbag',
    path: '/Users/dev/grassbag',
    branch: 'main',
    explicit: true,
    sessionCount: 3,
  );
  const wsApi = WorkspaceItem(
    id: 'ws-api',
    name: 'cloud-gateway',
    path: '/Users/dev/cloud-gateway',
    branch: 'feat/v2',
    explicit: true,
    sessionCount: 2,
  );
  const effortOptions = <ModelEffortOption>[
    ModelEffortOption(id: 'low', name: 'Low'),
    ModelEffortOption(id: 'medium', name: 'Medium'),
    ModelEffortOption(id: 'high', name: 'High'),
  ];
  const modelEntry = ModelCatalogEntry(
    id: 'claude-sonnet-4',
    name: 'Claude Sonnet 4',
    providerId: 'anthropic',
    providerName: 'Anthropic',
    efforts: effortOptions,
    defaultEffort: 'high',
    contextWindow: 200000,
  );
  const modelGroup = ModelCatalogGroup(
    id: 'anthropic',
    name: 'Anthropic',
    routable: true,
    models: [modelEntry],
  );
  final sessions = withSessions
      ? <ChatSessionItem>[
          ChatSessionItem(
            id: 'sess-1',
            title: '输入栏液态玻璃与窄屏节奏精修',
            group: '今天',
            workspaceId: wsMain.id,
            workspaceName: wsMain.name,
            cwd: wsMain.path,
            updatedAt: now - 2 * 60 * 1000,
            pinned: true,
          ),
          ChatSessionItem(
            id: 'sess-2',
            title: '侧边栏分组层次与筛选胶囊重构',
            group: '今天',
            workspaceId: wsMain.id,
            workspaceName: wsMain.name,
            cwd: wsMain.path,
            updatedAt: now - 18 * 60 * 1000,
            running: true,
          ),
          ChatSessionItem(
            id: 'sess-3',
            title: '小屏键盘弹起空态防裁切验证',
            group: '昨天',
            workspaceId: wsMain.id,
            workspaceName: wsMain.name,
            cwd: wsMain.path,
            updatedAt: now - 26 * 3600 * 1000,
            unread: true,
          ),
          ChatSessionItem(
            id: 'sess-4',
            title: '流式心跳超时与重连退避排查',
            group: '今天',
            workspaceId: wsApi.id,
            workspaceName: wsApi.name,
            cwd: wsApi.path,
            updatedAt: now - 45 * 60 * 1000,
            pendingApproval: true,
          ),
          ChatSessionItem(
            id: 'sess-5',
            title: '网关路由灰度发布回滚方案',
            group: '本周',
            workspaceId: wsApi.id,
            workspaceName: wsApi.name,
            cwd: wsApi.path,
            updatedAt: now - 3 * 24 * 3600 * 1000,
          ),
        ]
      : const <ChatSessionItem>[];

  final attachments = withActiveDraft
      ? <ComposerAttachment>[
          ComposerAttachment(
            id: 'att-spec',
            name: 'liquid-glass-spec.md',
            mimeType: 'text/markdown',
            sizeBytes: 18432,
            bytes: Uint8List.fromList('# Spec'.codeUnits),
          ),
          ComposerAttachment(
            id: 'att-log',
            name: 'layout-trace.json',
            mimeType: 'application/json',
            sizeBytes: 6144,
            bytes: Uint8List.fromList('{}'.codeUnits),
          ),
        ]
      : const <ComposerAttachment>[];

  return base.copyWith(
    glassTier: glassTier,
    activeHostId: host.id,
    hosts: [base.localHost, host],
    connectionPhase: ConnectionPhase.connected,
    hydratingDomains: false,
    loadingSessions: false,
    workspaces: const [wsMain, wsApi],
    activeWorkspace: wsMain.id,
    modelGroups: const [modelGroup],
    activeModelId: modelEntry.id,
    activeModelProvider: modelGroup.id,
    modelShort: 'Claude Sonnet 4',
    modelEffortId: 'high',
    modelEffort: '深度',
    sessions: sessions,
    activeSessionId: activeSessionId,
    sessionGroupMode: SessionGroupMode.workspace,
    pendingAttachments: attachments,
    tipIndex: 0,
  );
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('R3-U5 Apple Liquid Glass Composer, Shell, Drawer & Empty State', () {
    testWidgets('Chat Shell Light (390x844) renders floating nav, empty state & composer cleanly',
        (tester) async {
      _configurePhoneViewport(tester);
      final container = ProviderContainer();
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = _seedFlagshipState(container.read(appProvider));
      ctrl.setComposerDraftForActiveHost(
        '请检查 @app/lib/ui/chat/composer_bar.dart:L12-L48 的窄屏布局节奏',
      );

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        _wrapTestApp(
          const GrassBagShell(),
          container: container,
          boundaryKey: boundaryKey,
          brightness: Brightness.light,
        ),
      );
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump(const Duration(milliseconds: 300));

      final isBeforeCapture = (Platform.environment['GB_CAPTURE_BEFORE'] ?? '').isNotEmpty;
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('composer-pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('composer-action-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('composer-model-pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('composer-plus-btn')), findsOneWidget);
      expect(find.text('Mac Studio'), findsWidgets);
      expect(find.text('liquid-glass-spec.md'), findsOneWidget);
      expect(find.text('梳理 Git 改动'), findsOneWidget);
      expect(find.text('整理项目文档'), findsOneWidget);
      if (!isBeforeCapture) {
        expect(find.text('增强'), findsOneWidget);
        // Verify bottom suggestion cards never collide with or hide under the floating composer!
        final composerTop = tester.getTopLeft(find.byKey(const ValueKey('composer-pill'))).dy;
        final bottomCardBottom = tester.getBottomLeft(find.text('总结未提交变更风险')).dy;
        expect(bottomCardBottom, lessThan(composerTop));
      }

      await _maybeSaveScreenshot(tester, boundaryKey, 'u5-chat-shell-light.png');

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('Chat Shell Dark (390x844) renders floating nav, empty state & composer cleanly',
        (tester) async {
      _configurePhoneViewport(tester);
      final container = ProviderContainer();
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = _seedFlagshipState(container.read(appProvider));
      ctrl.setComposerDraftForActiveHost(
        '请检查 @app/lib/ui/chat/composer_bar.dart:L12-L48 的窄屏布局节奏',
      );

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        _wrapTestApp(
          const GrassBagShell(),
          container: container,
          boundaryKey: boundaryKey,
          brightness: Brightness.dark,
        ),
      );
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump(const Duration(milliseconds: 300));

      final isBeforeCapture = (Platform.environment['GB_CAPTURE_BEFORE'] ?? '').isNotEmpty;
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('composer-pill')), findsOneWidget);
      expect(find.byKey(const ValueKey('composer-action-btn')), findsOneWidget);
      expect(find.text('Mac Studio'), findsWidgets);
      if (!isBeforeCapture) {
        expect(find.text('增强'), findsOneWidget);
        final composerTop = tester.getTopLeft(find.byKey(const ValueKey('composer-pill'))).dy;
        final bottomCardBottom = tester.getBottomLeft(find.text('总结未提交变更风险')).dy;
        expect(bottomCardBottom, lessThan(composerTop));
      }

      await _maybeSaveScreenshot(tester, boundaryKey, 'u5-chat-shell-dark.png');

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('Sessions Drawer Dark (390x844) renders grouped sessions & active glass pill',
        (tester) async {
      _configurePhoneViewport(tester);
      final container = ProviderContainer();
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = _seedFlagshipState(
        container.read(appProvider),
        activeSessionId: 'sess-1',
        withActiveDraft: false,
      );

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        _wrapTestApp(
          Scaffold(
            body: Stack(
              children: [
                const Positioned.fill(child: GrassBagCanvasBackground()),
                Align(
                  alignment: Alignment.centerLeft,
                  child: SizedBox(
                    width: 324,
                    height: 844,
                    child: SessionsSidebar(
                      isTabletDocked: false,
                      onOpenTerminal: () {},
                      onOpenFeatures: () {},
                      onOpenSettings: () {},
                      onOpenHostsSettings: () {},
                    ),
                  ),
                ),
              ],
            ),
          ),
          container: container,
          boundaryKey: boundaryKey,
          brightness: Brightness.dark,
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('drawer-new-chat-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('drawer-temp-chat-btn')), findsOneWidget);
      expect(find.byKey(const ValueKey('drawer-host-name')), findsOneWidget);
      expect(find.byKey(const ValueKey('drawer-host-status')), findsOneWidget);
      expect(find.text('输入栏液态玻璃与窄屏节奏精修'), findsOneWidget);
      expect(find.text('grassbag'), findsWidgets);
      expect(find.text('cloud-gateway'), findsWidgets);
      expect(find.text('3'), findsOneWidget);
      expect(find.text('2'), findsOneWidget);

      await _maybeSaveScreenshot(tester, boundaryKey, 'u5-drawer-dark.png');

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('Empty state stays unclipped on compact 390x667 & keyboard-open viewports',
        (tester) async {
      _configurePhoneViewport(
        tester,
        size: const Size(390, 667),
        viewInsets: const FakeViewPadding(bottom: 300),
      );
      final container = ProviderContainer();
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = _seedFlagshipState(
        container.read(appProvider),
        withActiveDraft: false,
      );

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        _wrapTestApp(
          Scaffold(
            body: Stack(
              children: [
                const Positioned.fill(child: GrassBagCanvasBackground()),
                SafeArea(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                    child: ChatEmptyState(
                      keyboardOpen: true,
                      keyboardProgress: 1.0,
                      onSuggestionTap: (_) {},
                    ),
                  ),
                ),
              ],
            ),
          ),
          container: container,
          boundaryKey: boundaryKey,
          brightness: Brightness.light,
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('empty-chat-permission')), findsOneWidget);
      expect(find.byKey(const ValueKey('empty-temp-chat-toggle')), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('Composer state switches cleanly on 390pt viewport without overflow or height jitter',
        (tester) async {
      _configurePhoneViewport(tester);
      final container = ProviderContainer();
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = _seedFlagshipState(
        container.read(appProvider),
        withActiveDraft: false,
      );

      final textCtrl = GrassBagComposerTextController();
      addTearDown(textCtrl.dispose);
      final focusNode = FocusNode();
      addTearDown(focusNode.dispose);

      final boundaryKey = GlobalKey();
      await tester.pumpWidget(
        _wrapTestApp(
          Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: ChatComposerDock(
                controller: textCtrl,
                focusNode: focusNode,
                onOpenTerminal: () {},
              ),
            ),
          ),
          container: container,
          boundaryKey: boundaryKey,
          brightness: Brightness.dark,
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      final emptyHeight = tester.getSize(find.byKey(const ValueKey('composer-pill'))).height;

      // Insert an atomic reference token + text and verify zero overflow & smooth bounded growth.
      textCtrl.setTextHydratingTokens('分析 @app/lib/ui/chat/composer_bar.dart:L10-L30');
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      expect(find.text('composer_bar.dart'), findsOneWidget);
      expect(find.text('L10-30'), findsOneWidget);

      // Add pending attachments and verify rail expands cleanly.
      ctrl.addPendingAttachment(
        ComposerAttachment(
          id: 'att-1',
          name: 'architecture.md',
          mimeType: 'text/markdown',
          sizeBytes: 4096,
          bytes: Uint8List.fromList('# arch'.codeUnits),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.takeException(), isNull);
      expect(find.text('architecture.md'), findsOneWidget);
      final withAttHeight = tester.getSize(find.byKey(const ValueKey('composer-pill'))).height;
      expect(withAttHeight, greaterThan(emptyHeight));

      // Remove attachment and verify height settles back without exception.
      ctrl.removePendingAttachment('att-1');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(tester.takeException(), isNull);
      final afterRemoveHeight = tester.getSize(find.byKey(const ValueKey('composer-pill'))).height;
      expect(afterRemoveHeight, lessThan(withAttHeight));

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 2));
    });
  });
}
