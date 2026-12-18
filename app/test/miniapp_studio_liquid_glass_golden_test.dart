import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart' show SduiSurfaceMeta, SduiView;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/mini_app_studio_ide.dart';
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui/features/sdui_extensions_page.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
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
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('ArialUnicode', ['/System/Library/Fonts/Supplemental/Arial Unicode.ttf']);
  await tryLoad('FlutterTest', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('SFMono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('monospace', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('Roboto', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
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

class _StaticSduiController extends GrassBagController {
  _StaticSduiController({
    List<SduiSurfaceMeta> surfaces = const [],
    ConnectionPhase phase = ConnectionPhase.connected,
    this.loadGate,
  }) : super() {
    setGlassTier(GrassBagGlassTier.frosted);
    state = state.copyWith(
      connectionPhase: phase,
      sduiSurfaces: surfaces,
    );
  }

  final Completer<void>? loadGate;

  @override
  Future<void> refreshSduiSurfaces({bool silent = false}) async {
    final gate = loadGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
  }

  @override
  Future<SduiView> loadSduiView(String viewId) async {
    final gate = loadGate;
    if (gate != null && !gate.isCompleted) {
      await gate.future;
    }
    return SduiView(viewId: viewId, title: '', root: const {});
  }
}

/// Delegating kernel wrapper overriding [descriptor] to verify UI pages read
/// runtime identity dynamically from [AgentKernelPort] with zero DSH hardcoding.
class _CustomDescriptorKernel implements AgentKernelPort {
  _CustomDescriptorKernel(this._delegate, this._descriptor);

  final AgentKernelPort _delegate;
  final KernelRuntimeDescriptor _descriptor;

  @override
  KernelRuntimeDescriptor get descriptor => _descriptor;

  @override
  KernelCapabilities get capabilities => _delegate.capabilities;

  @override
  KernelAuthPolicy get authPolicy => _delegate.authPolicy;

  @override
  KernelSettingsPort get settingsPort => _delegate.settingsPort;

  @override
  KernelBundlePolicy get bundlePolicy => _delegate.bundlePolicy;

  @override
  SchemaNormalizerPort get schemaNormalizer => _delegate.schemaNormalizer;

  @override
  ProviderCodecPort get providerCodec => _delegate.providerCodec;

  @override
  InteractionKind classifyInteractionKind(String wireKind) =>
      _delegate.classifyInteractionKind(wireKind);

  @override
  String wireKindForInteraction(InteractionKind kind) =>
      _delegate.wireKindForInteraction(kind);

  @override
  RuntimeModuleApproval? decodeRuntimeModuleApproval({
    required String interactionId,
    required String wireKind,
    required Map<String, dynamic> payload,
    String? sessionId,
    String? subagentLabel,
    String? defaultModuleName,
    String? defaultSummary,
  }) =>
      _delegate.decodeRuntimeModuleApproval(
        interactionId: interactionId,
        wireKind: wireKind,
        payload: payload,
        sessionId: sessionId,
        subagentLabel: subagentLabel,
        defaultModuleName: defaultModuleName,
        defaultSummary: defaultSummary,
      );

  @override
  List<RuntimeDynamicModuleEntry> decodeDynamicModules(
    Map<String, dynamic> rawResponse,
  ) =>
      _delegate.decodeDynamicModules(rawResponse);

  @override
  String formatSavingLabel({
    required bool saving,
    required bool dirty,
    required String submitLabel,
  }) =>
      _delegate.formatSavingLabel(
        saving: saving,
        dirty: dirty,
        submitLabel: submitLabel,
      );

  @override
  String formatSaveErrorTitle() => _delegate.formatSaveErrorTitle();

  @override
  String formatDeleteEntryMessage() => _delegate.formatDeleteEntryMessage();
}

void _configureViewport(
  WidgetTester tester,
  Size size, {
  FakeViewPadding padding = const FakeViewPadding(top: 44, bottom: 34),
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = padding;
  tester.view.padding = padding;
  addTearDown(tester.view.reset);
}

Widget _wrapPage(
  Widget home, {
  required ProviderContainer container,
  required GlobalKey boundaryKey,
  required Brightness brightness,
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
}) {
  final captureRealFonts = (Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty;
  final baseTheme = GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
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
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: RepaintBoundary(
        key: boundaryKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: theme,
          builder: (context, child) {
            Widget body = GrassBagGlassTierScope(
              tier: tier,
              child: GlassAccessibilityScope(
                child: GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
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
            return body;
          },
          home: home,
        ),
      ),
    ),
  );
}

void main() {
  setUp(() async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GbMiniAppRegistry.instance.resetForTest();
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  final tag = Platform.environment['GB_SCREENSHOT_TAG'] ?? 'after';

  group('R4-U6 Mini-Apps Center Liquid Glass & Kernel-Neutral Copy', () {
    testWidgets('renders Light & Dark MiniAppsCenterPage cleanly with Fresnel glass surfaces and zero DSH hardcoding', (tester) async {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        _configureViewport(tester, const Size(390, 844));
        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.frosted);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        final key = GlobalKey();
        await tester.pumpWidget(
          _wrapPage(
            const MiniAppsCenterPage(),
            container: container,
            boundaryKey: key,
            brightness: brightness,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
        expect(find.byType(GrassBagFresnelGlassSurface), findsWidgets);
        expect(find.byKey(const ValueKey('studio-developer-tools')), findsOneWidget);

        final name = brightness == Brightness.light ? 'light' : 'dark';
        await _maybeSaveScreenshot(tester, key, '${tag}_miniapps_${name}_list.png');

        if (brightness == Brightness.light) {
          // Verify developer tools -> Built-in Skill & AI Skills sheets have zero DSH hardcoding
          await tester.tap(find.byKey(const ValueKey('studio-developer-tools')));
          await tester.pumpAndSettle();
          await tester.tap(find.text('内置 AI Skill'));
          await tester.pumpAndSettle();
          expect(find.text('一键同步到本机引擎'), findsOneWidget);
          expect(find.textContaining('本机 DSH'), findsNothing);
          await tester.tapAt(const Offset(10, 40));
          await tester.pumpAndSettle();

          await tester.tap(find.byKey(const ValueKey('studio-developer-tools')));
          await tester.pumpAndSettle();
          await tester.tap(find.textContaining('AI 技能中心').first);
          await tester.pumpAndSettle();
          expect(find.text('同步全部技能到主对话'), findsOneWidget);
          expect(find.textContaining('DSH 主对话'), findsNothing);
          expect(find.textContaining('到 DSH'), findsNothing);
        }
      }
    });

    testWidgets('renders frameless 70dp Liquid Glass empty hero when catalog has zero apps', (tester) async {
      _configureViewport(tester, const Size(390, 844));
      final ctrl = GrassBagController();
      ctrl.setGlassTier(GrassBagGlassTier.frosted);
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapPage(
          const MiniAppsCenterPage(showBuiltInExamples: false),
          container: container,
          boundaryKey: key,
          brightness: Brightness.light,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      expect(tester.takeException(), isNull);
      expect(find.byType(GrassBagEmptyStateCard), findsNothing);
      final badge = find.byKey(const ValueKey('miniapps-empty-hero-badge'));
      expect(badge, findsOneWidget);
      expect(tester.getSize(badge), const Size(70, 70));
      expect(find.text('暂无小程序'), findsOneWidget);
      expect(find.text('导入安装包'), findsOneWidget);

      await _maybeSaveScreenshot(tester, key, '${tag}_miniapps_light_empty.png');
    });
  });

  group('R4-U6 SDUI Extensions Page Frameless Empty & Edge-Faded Tabs', () {
    testWidgets('renders frameless 70dp empty hero in Light & Dark and ShaderMask tab strip without boxy cards', (tester) async {
      const sampleSurfaces = [
        SduiSurfaceMeta(id: 'host-diagnostics', title: '主机诊断', subtitle: '状态概览'),
        SduiSurfaceMeta(id: 'runtime-metrics', title: '运行时指标', subtitle: '延迟与吞吐'),
        SduiSurfaceMeta(id: 'plugin-inspector', title: '插件拓扑', subtitle: '扩展视图'),
        SduiSurfaceMeta(id: 'network-relay', title: '中继链路', subtitle: '局域网桥接'),
      ];
      for (final brightness in [Brightness.light, Brightness.dark]) {
        _configureViewport(tester, const Size(390, 844));
        final ctrl = _StaticSduiController(
          surfaces: brightness == Brightness.dark ? sampleSurfaces : const [],
        );
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        final key = GlobalKey();
        await tester.pumpWidget(
          _wrapPage(
            const SduiExtensionsPage(),
            container: container,
            boundaryKey: key,
            brightness: brightness,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(tester.takeException(), isNull);
        expect(find.byType(GrassBagEmptyStateCard), findsNothing);
        final badge = find.byKey(const ValueKey('sdui-empty-hero-badge'));
        expect(badge, findsOneWidget);
        expect(tester.getSize(badge), const Size(70, 70));
        expect(find.text('重新加载'), findsOneWidget);
        if (brightness == Brightness.dark) {
          expect(find.byType(ShaderMask), findsWidgets);
        }

        final name = brightness == Brightness.light ? 'light' : 'dark';
        await _maybeSaveScreenshot(tester, key, '${tag}_sdui_${name}_empty.png');
      }
    });

    testWidgets('renders frameless floating loading pill while loading SDUI view', (tester) async {
      _configureViewport(tester, const Size(390, 844));
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final ctrl = _StaticSduiController(loadGate: gate);
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapPage(
          const SduiExtensionsPage(),
          container: container,
          boundaryKey: key,
          brightness: Brightness.dark,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));

      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('sdui-loading')), findsOneWidget);
      expect(find.text('正在加载扩展面板…'), findsOneWidget);
      expect(find.byType(GrassBagCard), findsNothing);

      gate.complete();
      await tester.pumpAndSettle();
    });
  });

  group('R4-U6 Mini-App Studio IDE Liquid Glass & Kernel Decoupling', () {
    testWidgets('renders Desktop & Mobile Studio IDE with Fresnel panels, ShaderMask strips, and zero DSH copy', (tester) async {
      final starter = createBlankScriptingTemplate();

      // 1. Desktop 980x620 Dark with Skill & Snippets sidebar open
      {
        _configureViewport(
          tester,
          const Size(980, 620),
          padding: const FakeViewPadding(top: 12, bottom: 12),
        );
        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.frosted);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        final key = GlobalKey();
        await tester.pumpWidget(
          _wrapPage(
            MiniAppStudioIdePage(initialPackage: starter),
            container: container,
            boundaryKey: key,
            brightness: Brightness.dark,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        await tester.tap(find.byTooltip('内置 Skill 与代码片段'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        expect(tester.takeException(), isNull);
        expect(find.byType(GrassBagFresnelGlassSurface), findsWidgets);
        expect(find.byType(ShaderMask), findsWidgets);
        expect(find.textContaining('直接复用主对话预设与 miniapp_* 工具'), findsOneWidget);
        expect(find.textContaining('DSH'), findsNothing);

        await _maybeSaveScreenshot(tester, key, '${tag}_studio_ide_desktop_dark.png');
      }

      // 2. Mobile 390x844 Dark (Code Editor + Skills sheet zero DSH copy)
      {
        _configureViewport(tester, const Size(390, 844));
        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.frosted);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        final key = GlobalKey();
        await tester.pumpWidget(
          _wrapPage(
            MiniAppStudioIdePage(initialPackage: starter),
            container: container,
            boundaryKey: key,
            brightness: Brightness.dark,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
        expect(find.byType(ShaderMask), findsWidgets);

        await _maybeSaveScreenshot(tester, key, '${tag}_studio_ide_mobile_dark.png');

        // Verify Skills manager sheet has kernel-neutral copy
        await tester.tap(find.text('预览').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.tap(find.text('技能(2)'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('同步到主对话'), findsOneWidget);
        expect(find.textContaining('注册后的技能可被主对话 AI'), findsOneWidget);
        expect(find.textContaining('DSH'), findsNothing);
      }
    });

    testWidgets('collaboration menu header dynamically reads KernelRuntimeDescriptor.effectiveShortName', (tester) async {
      _configureViewport(
        tester,
        const Size(1200, 760),
        padding: const FakeViewPadding(top: 12, bottom: 12),
      );
      final ctrl = GrassBagController();
      ctrl.setGlassTier(GrassBagGlassTier.frosted);
      const customDescriptor = KernelRuntimeDescriptor(
        kernelId: 'mock-core',
        displayName: 'Mock Agent Runtime',
        shortName: 'CustomCore',
        configPathHint: '~/.mock/settings.json',
        installGuide: 'mock init',
      );
      ctrl.state = ctrl.state.copyWith(
        kernel: _CustomDescriptorKernel(ctrl.state.kernel, customDescriptor),
      );
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapPage(
          MiniAppStudioIdePage(initialPackage: createBlankScriptingTemplate()),
          container: container,
          boundaryKey: key,
          brightness: Brightness.dark,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      await tester.tap(find.text('主对话 AI'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 260));

      expect(tester.takeException(), isNull);
      expect(find.text('CustomCore 主对话 AI 协作'), findsOneWidget);
      expect(find.textContaining('DSH'), findsNothing);
    });
  });
}
