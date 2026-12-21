import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart'
    show NormalizedTurn, NormalizedUserMessage, NoticeStep, ToolStep;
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
  bool withPendingBackgroundSession = true,
  String? activeSessionId,
  List<NormalizedTurn> turns = const [],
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
            pendingApproval: withPendingBackgroundSession,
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
    turns: turns,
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
      expect(find.text('梳理 Git 改动'), findsNothing);
      expect(find.text('整理项目文档'), findsNothing);
      if (!isBeforeCapture) {
        expect(find.text('增强'), findsOneWidget);
        // Verify quiet context dock sits cleanly above the floating composer with zero overlap!
        final composerTop = tester.getTopLeft(find.byKey(const ValueKey('composer-pill'))).dy;
        final quietDockBottom =
            tester.getBottomLeft(find.byKey(const ValueKey('empty-quiet-context-dock'))).dy;
        expect(quietDockBottom, lessThan(composerTop));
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
        final quietDockBottom =
            tester.getBottomLeft(find.byKey(const ValueKey('empty-quiet-context-dock'))).dy;
        expect(quietDockBottom, lessThan(composerTop));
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

    List<NormalizedTurn> buildRichLiveTurns() {
      return const [
        NormalizedTurn(
          turnId: 'turn-live-1',
          stableKey: 'turn-live-1',
          status: 'completed',
          userMessage: NormalizedUserMessage(
            id: 'u-live-1',
            text: '请帮我核查顶部悬浮导航、底部输入栏与侧边栏在滚动经过高亮代码块和彩色气泡时的液态玻璃透底折射表现。',
          ),
          steps: [
            ToolStep(
              callId: 'call-read-1',
              name: 'read_file',
              title: '读取 grassbag_shell.dart · 顶部悬浮玻璃层',
              status: 'completed',
              summary: '已定位 GrassBagGlassBarLayer 与底部 scrim 透明度配置',
              durationMs: 280,
            ),
            ToolStep(
              callId: 'call-read-2',
              name: 'read_file',
              title: '读取 composer_bar.dart · 悬浮输入栏胶囊',
              status: 'completed',
              summary: '已核对 BackdropFilter sigma 26 与 Fresnel 微边',
              durationMs: 190,
            ),
          ],
          assistantText: '''
已定位影响液态玻璃实景通透度的三个关键参数，并将悬浮层透明度校准至原生 iOS 27 区间：

```dart
final liveTint = t.isDark
    ? Color.lerp(t.cardSolid, const Color(0xFF0E1726), 0.30)!
        .withValues(alpha: 0.44)
    : Colors.white.withValues(alpha: 0.56);

const double navSigma = 18.0;
const double composerSigma = 18.0;
const String glassProfile = "iOS 27 Liquid Glass · Live Backdrop";
final backdrop = BackdropFilter(
  filter: ui.ImageFilter.blur(sigmaX: navSigma, sigmaY: composerSigma),
  child: GrassBagFresnelGlassSurface(tintColor: liveTint),
);
```

这样当消息流滚动到悬浮胶囊背后时，既保持前景文字高对比度，又能自然透出背后的色彩光晕。
''',
        ),
        NormalizedTurn(
          turnId: 'turn-live-2',
          stableKey: 'turn-live-2',
          status: 'completed',
          userMessage: NormalizedUserMessage(
            id: 'u-live-2',
            text: '把侧边栏抽屉覆盖在活跃对话上时的透底模糊和背景遮罩压暗比例也一并校准，确保一眼看清真实的液态玻璃层次！',
          ),
          steps: [
            ToolStep(
              callId: 'call-edit-1',
              name: 'edit_file',
              title: '更新 sessions_drawer.dart · 28pt 柔焦透底面板',
              status: 'completed',
              summary: '深色 0.50 / 浅色 0.62 柔焦玻璃 + 3×18 主题选中竖条',
              durationMs: 420,
            ),
            NoticeStep(
              level: 'warn',
              text: '提示：侧边栏遮罩压暗从 48% 下调至 22%，避免先压暗背景再模糊导致发灰。',
            ),
          ],
          assistantText: '''
同步校准了三处滚动透底细节并完成 390pt 窄屏实景复核：

```swift
// iOS 27 Liquid Glass optical calibration
struct LiquidChromeMetrics {
    static let lightAlpha: Double = 0.58
    static let darkAlpha: Double  = 0.48
    static let blurSigma: Double  = 26.0
    static let drawerSigma: Double = 28.0
}
```

- **顶部悬浮导航**：取消过厚顶雾遮挡，让彩色气泡与工具状态卡直接滚入胶囊后方。
- **底部悬浮输入栏**：保留纯 Alpha 附件渐隐，同时清晰透出下方代码块的高亮色彩。
''',
        ),
        NormalizedTurn(
          turnId: 'turn-live-3',
          stableKey: 'turn-live-3',
          status: 'completed',
          userMessage: NormalizedUserMessage(
            id: 'u-live-3',
            text: '很好！再输出一段终端构建检查结果与 JSON 指标，验证底部输入栏压在彩色内容上方时的文字清晰度。',
          ),
          steps: [
            ToolStep(
              callId: 'call-test-1',
              name: 'run_tests',
              title: 'flutter test · 360 项回归与窄屏布局检查',
              status: 'completed',
              summary: '360/360 passed · 0 analyzer issues · 5/5 invariants',
              durationMs: 1240,
            ),
          ],
          assistantText: '''
实景构建与质量门禁指标已汇总：

```json
{
  "glassTier": "liquid",
  "navBar": { "sigma": 24, "lightAlpha": 0.60, "darkAlpha": 0.48 },
  "composer": { "sigma": 26, "lightAlpha": 0.58, "darkAlpha": 0.48 },
  "drawer": { "sigma": 28, "lightAlpha": 0.62, "darkAlpha": 0.50 },
  "qualityGate": "3/3 green"
}
```

所有关键交互键与无障碍语义保持 100% 兼容，无任何裁切或脏阴影。
''',
        ),
      ];
    }

    Future<void> scrollChatToMidContent(WidgetTester tester, double fraction) async {
      final scrollables = find.byType(Scrollable);
      for (final elem in scrollables.evaluate()) {
        final state = (elem as StatefulElement).state;
        if (state is ScrollableState &&
            state.widget.axisDirection == AxisDirection.down &&
            state.position.maxScrollExtent > 120.0) {
          final target = (state.position.maxScrollExtent * fraction).clamp(
            0.0,
            state.position.maxScrollExtent,
          );
          state.position.jumpTo(target);
          break;
        }
      }
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(milliseconds: 150));
    }

    testWidgets(
      'Live Active Chat Glass Light (390x844) shows real BackdropFilter refraction behind top nav & composer',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        _configurePhoneViewport(tester);
        final container = ProviderContainer();
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = _seedFlagshipState(
          container.read(appProvider),
          glassTier: GrassBagGlassTier.liquid,
          activeSessionId: 'sess-1',
          withPendingBackgroundSession: false,
          turns: buildRichLiveTurns(),
        );
        ctrl.setComposerDraftForActiveHost(
          '继续检查 @app/lib/ui/chat/composer_bar.dart:L12-L48 的透光效果',
        );

        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          _wrapTestApp(
            const GrassBagShell(),
            container: container,
            boundaryKey: boundaryKey,
            brightness: Brightness.light,
            glassTier: GrassBagGlassTier.liquid,
          ),
        );
        await tester.pump(const Duration(milliseconds: 600));
        await scrollChatToMidContent(tester, 0.36);

        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('composer-pill')), findsOneWidget);
        await _maybeSaveScreenshot(tester, boundaryKey, 'u5-live-glass-light.png');

        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(seconds: 2));
      },
    );

    testWidgets(
      'Live Active Chat Glass Dark (390x844) shows real BackdropFilter refraction behind top nav & composer',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        _configurePhoneViewport(tester);
        final container = ProviderContainer();
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = _seedFlagshipState(
          container.read(appProvider),
          glassTier: GrassBagGlassTier.liquid,
          activeSessionId: 'sess-1',
          withPendingBackgroundSession: false,
          turns: buildRichLiveTurns(),
        );
        ctrl.setComposerDraftForActiveHost(
          '继续检查 @app/lib/ui/chat/composer_bar.dart:L12-L48 的透光效果',
        );

        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          _wrapTestApp(
            const GrassBagShell(),
            container: container,
            boundaryKey: boundaryKey,
            brightness: Brightness.dark,
            glassTier: GrassBagGlassTier.liquid,
          ),
        );
        await tester.pump(const Duration(milliseconds: 600));
        await scrollChatToMidContent(tester, 0.36);

        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('composer-pill')), findsOneWidget);
        await _maybeSaveScreenshot(tester, boundaryKey, 'u5-live-glass-dark.png');

        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(seconds: 2));
      },
    );

    testWidgets(
      'Live Floating Drawer over Active Chat Dark (390x844) shows translucent blur over live chat bubbles & code',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        _configurePhoneViewport(tester);
        final container = ProviderContainer();
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = _seedFlagshipState(
          container.read(appProvider),
          glassTier: GrassBagGlassTier.liquid,
          activeSessionId: 'sess-1',
          withPendingBackgroundSession: false,
          withActiveDraft: false,
          turns: buildRichLiveTurns(),
        );

        final boundaryKey = GlobalKey();
        await tester.pumpWidget(
          _wrapTestApp(
            const GrassBagShell(),
            container: container,
            boundaryKey: boundaryKey,
            brightness: Brightness.dark,
            glassTier: GrassBagGlassTier.liquid,
          ),
        );
        await tester.pump(const Duration(milliseconds: 700));
        await scrollChatToMidContent(tester, 0.36);

        // Open the real floating Liquid Glass phone drawer directly on top of the active chat!
        await tester.tap(find.byKey(const ValueKey('top-left-false')));
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 650));

        expect(tester.takeException(), isNull);
        expect(find.byKey(const ValueKey('drawer-new-chat-btn')), findsOneWidget);
        expect(find.byKey(const ValueKey('drawer-host-name')), findsOneWidget);
        await _maybeSaveScreenshot(tester, boundaryKey, 'u5-live-drawer-dark.png');

        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(seconds: 2));
      },
    );
  });
}
