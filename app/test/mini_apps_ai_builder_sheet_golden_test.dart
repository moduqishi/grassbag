import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/mini_apps_page.dart';
import 'package:grassbag/ui_adapter/mini_app_launch_route.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

String? _findCupertinoIconsFontPath() {
  final home = Platform.environment['HOME'] ?? '';
  final direct =
      '$home/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf';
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

  const cjkFallback = [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ];
  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', cjkFallback);
  await tryLoad('Hiragino Sans GB', cjkFallback);
  await tryLoad('Songti SC', [
    '/System/Library/Fonts/Supplemental/Songti.ttc',
    ...cjkFallback,
  ]);
  await tryLoad('Georgia', [
    '/System/Library/Fonts/Supplemental/Georgia.ttf',
    ...cjkFallback,
  ]);
  await tryLoad('ArialUnicode', [
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('FlutterTest', cjkFallback);
  await tryLoad('Roboto', cjkFallback);
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    ...cjkFallback,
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

/// Delegating [AgentKernelPort] overriding [descriptor] and [capabilities] to
/// test non-RPC kernel fallback and dynamic kernel naming with zero DSH coupling.
class _OverrideKernelPort implements AgentKernelPort {
  _OverrideKernelPort(
    this._delegate, {
    required this.descriptor,
    required this.capabilities,
  });

  final AgentKernelPort _delegate;

  @override
  final KernelRuntimeDescriptor descriptor;

  @override
  final KernelCapabilities capabilities;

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

class _RecordingNavigatorObserver extends NavigatorObserver {
  final List<Route<dynamic>> pushedRoutes = <Route<dynamic>>[];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    pushedRoutes.add(route);
  }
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

Widget _wrapApp(
  Widget home, {
  required ProviderContainer container,
  Brightness brightness = Brightness.light,
  GrassBagGlassTier tier = GrassBagGlassTier.frosted,
  GlobalKey? boundaryKey,
  List<NavigatorObserver> observers = const [],
}) {
  final captureRealFonts =
      (Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty;
  final baseTheme =
      GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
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

  Widget app = MaterialApp(
    key: UniqueKey(),
    debugShowCheckedModeBanner: false,
    theme: theme,
    navigatorObservers: observers,
    builder: (ctx, child) {
      Widget body = GrassBagGlassTierScope(
        tier: tier,
        child: GlassAccessibilityScope(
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
      return body;
    },
    home: home,
  );

  if (boundaryKey != null) {
    app = RepaintBoundary(key: boundaryKey, child: app);
  }

  return UncontrolledProviderScope(
    container: container,
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: app,
    ),
  );
}

void main() {
  setUp(() async {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GbMiniAppRegistry.instance.resetForTest();
    GbMiniAppSkillRegistry.instance.resetForTest();
    MiniAppAppearanceStore.instance.resetForTest();
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  group('MiniAppCreationBrief structured prompt generation', () {
    test('defaults to auto formFactor, liquidGlass preset, and minimal permissions with zero DSH hardcoding', () {
      const brief = MiniAppCreationBrief(goal: '做一个离线每日记账本');
      expect(brief.formFactor, 'auto');
      expect(brief.themePreset, MiniAppThemePreset.liquidGlass);
      expect(brief.accentColor, isNull);
      expect(brief.exposeAiSkill, isFalse);
      expect(brief.enableInAppAi, isFalse);

      final prompt = brief.toPrompt(
        kernelName: 'AuroraCore',
        supportsRpcTools: true,
      );
      expect(prompt, contains('做一个离线每日记账本'));
      expect(prompt, contains('formFactor: "auto"'));
      expect(prompt, contains('liquidGlass'));
      expect(prompt, contains('Apple iOS 27'));
      expect(prompt, contains('最小权限：不要创建或注册 AI 技能'));
      expect(prompt, contains('最小权限：不要调用应用内嵌 AI 接口'));
      expect(prompt, contains('AuroraCore'));
      expect(prompt, contains('previewOnly: true'));
      expect(prompt.toUpperCase(), isNot(contains('DSH')));
    });

    test('carries custom formFactor, editorial/custom presets, accentColor, style note, capabilities, and offline fallback', () {
      const editorialBrief = MiniAppCreationBrief(
        goal: '个人读书摘录与书评笔记',
        formFactor: 'contentNotes',
        themePreset: MiniAppThemePreset.editorial,
        accentColor: 'coral',
      );
      final edPrompt = editorialBrief.toPrompt(
        kernelName: 'NebulaCore',
        supportsRpcTools: true,
      );
      expect(edPrompt, contains('formFactor: "contentNotes"'));
      expect(edPrompt, contains('"preset": "editorial"'));
      expect(edPrompt, contains('"accentColor": "coral"'));
      expect(edPrompt.toUpperCase(), isNot(contains('DSH')));

      const customBrief = MiniAppCreationBrief(
        goal: '多 Tab 家庭预算与资产仪表盘',
        formFactor: 'multiTabApp',
        themePreset: MiniAppThemePreset.custom,
        accentColor: '#2563EB',
        customStyleNote: '极简黑白杂志风，留白克制',
        exposeAiSkill: true,
        enableInAppAi: true,
      );
      final offlinePrompt = customBrief.toPrompt(
        kernelName: 'LiteCore',
        supportsRpcTools: false,
      );
      expect(offlinePrompt, contains('formFactor: "multiTabApp"'));
      expect(offlinePrompt, contains('"preset": "custom"'));
      expect(offlinePrompt, contains('"accentColor": "#2563EB"'));
      expect(offlinePrompt, contains('极简黑白杂志风，留白克制'));
      expect(offlinePrompt, contains('exposeAiSkill: true'));
      expect(offlinePrompt, contains('enableInAppAi: true'));
      expect(offlinePrompt, contains('LiteCore'));
      expect(offlinePrompt, contains('不支持实时工具连接'));
      expect(offlinePrompt, contains('gb-miniapp-patch'));
      expect(offlinePrompt.toUpperCase(), isNot(contains('DSH')));
    });
  });

  group('AI Builder 3-step Sheet Interactions & Guardrails', () {
    testWidgets('interactive selection of form factor, theme presets, accent swatch, style note, and AI skill hands off structured prompt to main chat', (tester) async {
      _configureViewport(tester, const Size(390, 844));
      final ctrl = GrassBagController();
      ctrl.setGlassTier(GrassBagGlassTier.frosted);
      const customDescriptor = KernelRuntimeDescriptor(
        kernelId: 'aurora',
        displayName: 'Aurora Runtime',
        shortName: 'AuroraCore',
        configPathHint: '~/.aurora/settings.json',
        installGuide: 'aurora init',
      );
      ctrl.state = ctrl.state.copyWith(
        kernel: _OverrideKernelPort(
          ctrl.state.kernel,
          descriptor: customDescriptor,
          capabilities: const KernelCapabilities.full(),
        ),
      );
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _wrapApp(
          const MiniAppsCenterPage(),
          container: container,
          brightness: Brightness.light,
        ),
      );
      await tester.pumpAndSettle();

      // Open the upgraded 3-step AI creation sheet
      await tester.tap(find.text('AI 创建'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('用 AI 创建小程序'), findsOneWidget);
      expect(find.text('一句话描述想法，AI 自动设计、校验并热预览'), findsOneWidget);

      // Submit button starts disabled while goal is empty
      final emptySubmit = tester.widget<GrassBagIos27ActionButton>(
        find.byKey(const ValueKey('ai-builder-submit')),
      );
      expect(emptySubmit.enabled, isFalse);

      // Step 1: tap starter idea + switch form factor to multiTabApp
      await tester.tap(find.byKey(const ValueKey('ai-builder-idea-ledger')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-builder-form-multiTabApp')));
      await tester.pumpAndSettle();

      // Step 2: select editorial first, then custom -> reveals 6 swatches + custom style note
      await tester.tap(find.byKey(const ValueKey('ai-builder-preset-editorial')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('ai-builder-preset-custom')),
      );
      await tester.tap(find.byKey(const ValueKey('ai-builder-preset-custom')));
      await tester.pumpAndSettle();

      for (final swatch in kMiniAppAccentSwatches) {
        expect(
          find.byKey(ValueKey('ai-builder-swatch-${swatch.id}')),
          findsOneWidget,
        );
      }
      await tester.tap(find.byKey(const ValueKey('ai-builder-swatch-amber')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('ai-builder-custom-style-input')),
        '极简黑白杂志风',
      );
      await tester.pumpAndSettle();

      // Step 3: enable exposeAiSkill
      final skillSwitch = find.byKey(const ValueKey('ai-builder-skill-switch'));
      await tester.ensureVisible(skillSwitch);
      await tester.tap(skillSwitch);
      await tester.pumpAndSettle();

      // Submit -> prefills main chat draft without auto-sending
      final submitBtn = find.byKey(const ValueKey('ai-builder-submit'));
      await tester.ensureVisible(submitBtn);
      await tester.tap(submitBtn);
      await tester.pumpAndSettle();

      final draft = ctrl.getComposerDraftForActiveHost();
      expect(draft, contains('离线记账本'));
      expect(draft, contains('formFactor: "multiTabApp"'));
      expect(draft, contains('"preset": "custom"'));
      expect(draft, contains('"accentColor": "amber"'));
      expect(draft, contains('极简黑白杂志风'));
      expect(draft, contains('exposeAiSkill: true'));
      expect(draft, contains('AuroraCore'));
      expect(draft.toUpperCase(), isNot(contains('DSH')));
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('enforces temporary chat disablement, existing draft preservation, and non-RPC kernel offline fallback', (tester) async {
      // 1. Temporary chat disables creation clearly
      {
        _configureViewport(tester, const Size(390, 844));
        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.frosted);
        ctrl.state = ctrl.state.copyWith(isTemporaryChat: true);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapApp(const MiniAppsCenterPage(), container: container),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('AI 创建'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('ai-builder-temp-chat-banner')), findsOneWidget);
        expect(find.text('临时聊天不支持创建持久化小程序'), findsOneWidget);
        final submit = tester.widget<GrassBagIos27ActionButton>(
          find.byKey(const ValueKey('ai-builder-submit')),
        );
        expect(submit.enabled, isFalse);
        expect(ctrl.getComposerDraftForActiveHost(), isEmpty);
      }

      // 2. Existing main-chat draft is strictly preserved (never overwritten)
      {
        _configureViewport(tester, const Size(390, 844));
        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.frosted);
        ctrl.prefillComposerPrompt('原主对话未发送草稿-绝不覆盖');
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapApp(const MiniAppsCenterPage(), container: container),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('AI 创建'));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('ai-builder-idea-habit')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('ai-builder-submit')));
        await tester.pumpAndSettle();

        expect(find.textContaining('主对话有未发送的草稿'), findsOneWidget);
        expect(ctrl.getComposerDraftForActiveHost(), '原主对话未发送草稿-绝不覆盖');
      }

      // 3. Kernel with miniAppRpcTools == false renders offline draft fallback with zero DSH copy
      {
        _configureViewport(tester, const Size(390, 844));
        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.frosted);
        const liteDescriptor = KernelRuntimeDescriptor(
          kernelId: 'lite-core',
          displayName: 'Lite Runtime',
          shortName: 'LiteCore',
          configPathHint: '~/.lite/config.json',
          installGuide: 'lite init',
        );
        ctrl.state = ctrl.state.copyWith(
          kernel: _OverrideKernelPort(
            ctrl.state.kernel,
            descriptor: liteDescriptor,
            capabilities: const KernelCapabilities.minimal(),
          ),
        );
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapApp(
            const MiniAppsCenterPage(showBuiltInExamples: false),
            container: container,
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('AI 创建').first);
        await tester.pumpAndSettle();

        expect(find.text('当前内核不支持实时连接，将为你生成离线草案'), findsOneWidget);
        expect(find.byKey(const ValueKey('ai-builder-offline-banner')), findsOneWidget);
        expect(find.textContaining('LiteCore'), findsOneWidget);
        expect(find.textContaining('DSH'), findsNothing);
        await tester.pump(const Duration(seconds: 2));
      }
    });

    testWidgets('zero RenderFlex overflow at 390x844 and 1024x768, reuses shared primitives, and launches Mini-Apps via GrassBagMiniAppRoute', (tester) async {
      for (final size in const [Size(390, 844), Size(1024, 768)]) {
        _configureViewport(
          tester,
          size,
          padding: size.width >= 760
              ? const FakeViewPadding(top: 12, bottom: 12)
              : const FakeViewPadding(top: 44, bottom: 34),
        );
        final ctrl = GrassBagController();
        ctrl.setGlassTier(GrassBagGlassTier.frosted);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);
        final observer = _RecordingNavigatorObserver();

        await tester.pumpWidget(
          _wrapApp(
            const MiniAppsCenterPage(),
            container: container,
            observers: [observer],
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(GrassBagNeutralGlassCard), findsWidgets);
        expect(find.byType(GrassBagFrostedIconBadge), findsWidgets);

        // Open sheet, expand custom swatches + advanced settings -> zero overflow
        await tester.tap(find.text('AI 创建'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const ValueKey('ai-builder-preset-custom')),
        );
        await tester.tap(find.byKey(const ValueKey('ai-builder-preset-custom')));
        await tester.pumpAndSettle();
        await tester.ensureVisible(
          find.byKey(const ValueKey('ai-builder-advanced-toggle')),
        );
        await tester.tap(find.byKey(const ValueKey('ai-builder-advanced-toggle')));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Close sheet
        await tester.tap(find.byTooltip('关闭'));
        await tester.pumpAndSettle();

        // Tap first built-in mini-app -> verify pushed route is GrassBagMiniAppRoute!
        final firstApp = GbMiniAppRegistry.instance.builtInApps.first;
        await tester.ensureVisible(find.text(firstApp.name));
        await tester.tap(find.text(firstApp.name));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 360));
        expect(tester.takeException(), isNull);
        expect(
          observer.pushedRoutes.any((r) => r is GrassBagMiniAppRoute<void>),
          isTrue,
          reason: 'Mini-App launch from MiniAppsCenterPage must use GrassBagMiniAppRoute',
        );
      }

      // Empty catalog reuses GrassBagFramelessEmptyState cleanly
      _configureViewport(tester, const Size(390, 844));
      final emptyCtrl = GrassBagController();
      emptyCtrl.setGlassTier(GrassBagGlassTier.frosted);
      final emptyContainer = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => emptyCtrl)],
      );
      addTearDown(emptyContainer.dispose);
      await tester.pumpWidget(
        _wrapApp(
          const MiniAppsCenterPage(showBuiltInExamples: false),
          container: emptyContainer,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(GrassBagFramelessEmptyState), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 2));
    });
  });

  group('M3-A Visual Comparison Captures (Real macOS CJK Fonts @2x)', () {
    testWidgets('captures m3a-compare-ai-builder-light.png (BEFORE | AFTER 390x844 Light)', (tester) async {
      if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isEmpty) return;
      _configureViewport(
        tester,
        const Size(844, 920),
        padding: FakeViewPadding.zero,
      );
      final ctrl = GrassBagController();
      ctrl.setGlassTier(GrassBagGlassTier.frosted);
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapApp(
          _ComparisonBoard(
            isDark: false,
            title: 'M3-A · AI 主导小程序 3 步极简创建引导流（浅色 390×844）',
            leftLabel: 'BEFORE · 旧版堆叠表单弹层',
            rightLabel: 'AFTER · iOS 27 极简 3 步引导 + 5 风格微缩预览',
            leftChild: _buildLegacyAiBuilderMockup(isDark: false),
            rightChild: _buildUpgradedAiBuilderPhoneScene(
              isDark: false,
              initialBrief: const MiniAppCreationBrief(
                goal: '做一个离线记账本：快速记录收支，按月查看分类统计，重开后记录还在。',
                formFactor: 'multiTabApp',
                themePreset: MiniAppThemePreset.liquidGlass,
              ),
              supportsRpcTools: true,
              kernelName: 'AgentCore',
              initialShowSwatches: false,
            ),
          ),
          container: container,
          brightness: Brightness.light,
          boundaryKey: key,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      await _maybeSaveScreenshot(tester, key, 'm3a-compare-ai-builder-light.png');
    });

    testWidgets('captures m3a-compare-ai-builder-dark.png (BEFORE | AFTER 390x844 Dark + Custom 6 Swatches)', (tester) async {
      if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isEmpty) return;
      _configureViewport(
        tester,
        const Size(844, 920),
        padding: FakeViewPadding.zero,
      );
      final ctrl = GrassBagController();
      ctrl.setGlassTier(GrassBagGlassTier.frosted);
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapApp(
          _ComparisonBoard(
            isDark: true,
            title: 'M3-A · 纯净午夜黑灰 + 透底液态玻璃 + 自定义 6 色点（深色 390×844）',
            leftLabel: 'BEFORE · 旧版深色表单弹层',
            rightLabel: 'AFTER · 选「自定义」展开 6 枚清亮 Apple HIG 色点',
            leftChild: _buildLegacyAiBuilderMockup(isDark: true),
            rightChild: _buildUpgradedAiBuilderPhoneScene(
              isDark: true,
              initialBrief: const MiniAppCreationBrief(
                goal: '做一个每日习惯打卡小程序，能看到连续天数、每周进度和最近的记录。',
                formFactor: 'singleTool',
                themePreset: MiniAppThemePreset.custom,
                accentColor: 'amber',
                customStyleNote: '极简黑白杂志风，留白克制、标题锐利',
              ),
              supportsRpcTools: true,
              kernelName: 'AgentCore',
              initialShowSwatches: true,
            ),
          ),
          container: container,
          brightness: Brightness.dark,
          boundaryKey: key,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      await _maybeSaveScreenshot(tester, key, 'm3a-compare-ai-builder-dark.png');
    });

    testWidgets('captures m3a-ai-builder-desktop-and-fallback.png (1024x768 Light & Dark + Non-RPC Fallback)', (tester) async {
      if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isEmpty) return;
      _configureViewport(
        tester,
        const Size(1480, 660),
        padding: FakeViewPadding.zero,
      );
      final ctrl = GrassBagController();
      ctrl.setGlassTier(GrassBagGlassTier.frosted);
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapApp(
          ColoredBox(
            color: const Color(0xFF0B0E14),
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'M3-A · 桌面宽屏（1024×768）舒展 AI 创建弹层与非支持内核离线草案降级对比',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFF1F5F9),
                      decoration: TextDecoration.none,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Expanded(
                    child: Row(
                      children: [
                        Expanded(
                          child: _DesktopSceneCard(
                            label: '浅色桌面端 1024×768 · 完整 5 风格微缩卡直显',
                            isDark: false,
                            child: _buildDesktopSheetScene(
                              isDark: false,
                              supportsRpcTools: true,
                              kernelName: 'AuroraCore',
                              initialBrief: const MiniAppCreationBrief(
                                goal: '做一个家庭周度预算与收支分析看板，支持分类折线图与导出。',
                                formFactor: 'dashboard',
                                themePreset: MiniAppThemePreset.editorial,
                                accentColor: 'emerald',
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: 18),
                        Expanded(
                          child: _DesktopSceneCard(
                            label: '深色桌面端 1024×768 · 非支持内核（miniAppRpcTools=false）离线草案降级',
                            isDark: true,
                            child: _buildDesktopSheetScene(
                              isDark: true,
                              supportsRpcTools: false,
                              kernelName: 'LiteCore',
                              initialBrief: const MiniAppCreationBrief(
                                goal: '做一个离线灵感卡片库，支持标签筛选与 Markdown 复制。',
                                formFactor: 'contentNotes',
                                themePreset: MiniAppThemePreset.liquidGlass,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          container: container,
          brightness: Brightness.dark,
          boundaryKey: key,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.takeException(), isNull);
      await _maybeSaveScreenshot(
        tester,
        key,
        'm3a-ai-builder-desktop-and-fallback.png',
      );
    });
  });
}

class _ComparisonBoard extends StatelessWidget {
  const _ComparisonBoard({
    required this.isDark,
    required this.title,
    required this.leftLabel,
    required this.rightLabel,
    required this.leftChild,
    required this.rightChild,
  });

  final bool isDark;
  final String title;
  final String leftLabel;
  final String rightLabel;
  final Widget leftChild;
  final Widget rightChild;

  @override
  Widget build(BuildContext context) {
    final bg = isDark ? const Color(0xFF0A0D12) : const Color(0xFFE9EEF5);
    final text = isDark ? const Color(0xFFF1F5F9) : const Color(0xFF0F172A);
    final sub = isDark ? const Color(0xFF94A3B8) : const Color(0xFF475569);
    return ColoredBox(
      color: bg,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(22, 16, 22, 18),
        child: Column(
          children: [
            Text(
              title,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: text,
                decoration: TextDecoration.none,
              ),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _PhoneFrame(
                    width: 390,
                    height: 844,
                    label: leftLabel,
                    labelColor: sub,
                    isDark: isDark,
                    child: leftChild,
                  ),
                  const SizedBox(width: 20),
                  _PhoneFrame(
                    width: 390,
                    height: 844,
                    label: rightLabel,
                    labelColor: text,
                    isDark: isDark,
                    child: rightChild,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PhoneFrame extends StatelessWidget {
  const _PhoneFrame({
    required this.width,
    required this.height,
    required this.label,
    required this.labelColor,
    required this.isDark,
    required this.child,
  });

  final double width;
  final double height;
  final String label;
  final Color labelColor;
  final bool isDark;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
            color: labelColor,
            decoration: TextDecoration.none,
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: FittedBox(
            fit: BoxFit.contain,
            child: Container(
              width: width,
              height: height,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(38),
                border: Border.all(
                  color: isDark
                      ? Colors.white.withValues(alpha: 0.14)
                      : const Color(0x220E1E32),
                  width: 1.5,
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: isDark ? 0.45 : 0.14),
                    blurRadius: 28,
                    offset: const Offset(0, 12),
                  ),
                ],
              ),
              child: ClipRSuperellipse(
                borderRadius: BorderRadius.circular(36),
                child: child,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _DesktopSceneCard extends StatelessWidget {
  const _DesktopSceneCard({
    required this.label,
    required this.isDark,
    required this.child,
  });

  final String label;
  final bool isDark;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
            color: Color(0xFFCBD5E1),
            decoration: TextDecoration.none,
          ),
        ),
        const SizedBox(height: 10),
        Expanded(
          child: ClipRSuperellipse(
            borderRadius: BorderRadius.circular(22),
            child: FittedBox(
              fit: BoxFit.contain,
              child: SizedBox(
                width: 1024,
                height: 768,
                child: child,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Faithful pre-M3-A visual baseline of the legacy AI builder modal sheet.
Widget _buildLegacyAiBuilderMockup({required bool isDark}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    isDark ? Brightness.dark : Brightness.light,
  );
  return Theme(
    data: tokens.toMaterialTheme().copyWith(
          textTheme: tokens.toMaterialTheme().textTheme.apply(
                fontFamily: 'HiraginoSansGB',
                fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
              ),
        ),
    child: Stack(
      fit: StackFit.expand,
      children: [
        const MiniAppsCenterPage(),
        ColoredBox(
          color: (isDark ? const Color(0xFF060910) : const Color(0xFF0E1E32))
              .withValues(alpha: isDark ? 0.56 : 0.34),
        ),
        Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: ClipRSuperellipse(
              borderRadius: BorderRadius.circular(28),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 20, sigmaY: 20),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                  decoration: ShapeDecoration(
                    color: isDark
                        ? const Color(0xFF1A1F29).withValues(alpha: 0.90)
                        : Colors.white.withValues(alpha: 0.90),
                    shape: RoundedSuperellipseBorder(
                      borderRadius: BorderRadius.circular(28),
                      side: BorderSide(
                        color: isDark
                            ? Colors.white.withValues(alpha: 0.14)
                            : const Color(0x220E1E32),
                        width: 1,
                      ),
                    ),
                  ),
                  child: Material(
                    type: MaterialType.transparency,
                    child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: Container(
                          width: 36,
                          height: 4,
                          margin: const EdgeInsets.only(bottom: 10),
                          decoration: BoxDecoration(
                            color: tokens.text3.withValues(alpha: 0.35),
                            borderRadius: BorderRadius.circular(99),
                          ),
                        ),
                      ),
                      Row(
                        children: [
                          GrassBagSquircleIcon(
                            icon: CupertinoIcons.sparkles,
                            color: tokens.primary,
                            size: 34,
                            iconSize: 16,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '用 AI 构建小程序',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                    color: tokens.text,
                                  ),
                                ),
                                Text(
                                  '写下需求，回到对话制作。保存后可直接打开。',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: tokens.text3,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          for (final l in const ['智能记账本', '习惯打卡', '番茄专注']) ...[
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 9,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: tokens.fill1,
                                borderRadius: BorderRadius.circular(99),
                                border: Border.all(color: tokens.sepStrong),
                              ),
                              child: Text(
                                l,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: tokens.text2,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6),
                          ],
                        ],
                      ),
                      const SizedBox(height: 10),
                      Container(
                        padding: const EdgeInsets.all(13),
                        decoration: BoxDecoration(
                          color: isDark
                              ? const Color(0xFF222834)
                              : const Color(0xFFF4F7FB),
                          borderRadius: BorderRadius.circular(18),
                          border: Border.all(color: tokens.sepStrong),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              height: 66,
                              width: double.infinity,
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: isDark
                                    ? const Color(0xFF151A22)
                                    : Colors.white,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: tokens.sepStrong),
                              ),
                              child: Text(
                                '比如：每天记一笔开销，月底按类别看统计…',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: tokens.text3,
                                ),
                              ),
                            ),
                            const SizedBox(height: 10),
                            Text(
                              '怎样算做好了？',
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: tokens.text,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Container(
                              height: 36,
                              width: double.infinity,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 8,
                              ),
                              decoration: BoxDecoration(
                                color: isDark
                                    ? const Color(0xFF151A22)
                                    : Colors.white,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: tokens.sepStrong),
                              ),
                              child: Text(
                                '例如：添加后能撤销，重开后数据还在（可选）',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: tokens.text3,
                                ),
                              ),
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                Icon(
                                  CupertinoIcons.bolt_circle_fill,
                                  size: 16,
                                  color: tokens.primary,
                                ),
                                const SizedBox(width: 7),
                                Expanded(
                                  child: Text(
                                    '生成可供 AI 调用的技能',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      color: tokens.text,
                                    ),
                                  ),
                                ),
                                GrassBagGlassSwitch(
                                  value: false,
                                  tier: GrassBagGlassTier.frosted,
                                  onChanged: (_) {},
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      Container(
                        height: 44,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: tokens.primary,
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text(
                          '填入主对话输入框',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: tokens.onPrimary,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          Expanded(
                            child: Container(
                              height: 40,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(99),
                                border: Border.all(color: tokens.sepStrong),
                              ),
                              child: Text(
                                '复制需求',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: tokens.text,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Container(
                              height: 40,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(99),
                                border: Border.all(color: tokens.sepStrong),
                              ),
                              child: Text(
                                '手动创建',
                                style: TextStyle(
                                  fontSize: 13,
                                  color: tokens.text,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

/// Real upgraded M3-A AI Builder Sheet rendered over the live MiniAppsCenterPage canvas.
Widget _buildUpgradedAiBuilderPhoneScene({
  required bool isDark,
  required MiniAppCreationBrief initialBrief,
  required bool supportsRpcTools,
  required String kernelName,
  required bool initialShowSwatches,
}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    isDark ? Brightness.dark : Brightness.light,
  );
  final sheetTint = isDark
      ? const Color(0xFF171B24).withValues(alpha: 0.78)
      : Colors.white.withValues(alpha: 0.78);
  return Theme(
    data: tokens.toMaterialTheme().copyWith(
          textTheme: tokens.toMaterialTheme().textTheme.apply(
                fontFamily: 'HiraginoSansGB',
                fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
              ),
        ),
    child: Stack(
      fit: StackFit.expand,
      children: [
        const MiniAppsCenterPage(),
        ColoredBox(
          color: (isDark ? const Color(0xFF05070B) : const Color(0xFF0E1E32))
              .withValues(alpha: isDark ? 0.36 : 0.16),
        ),
        Align(
          alignment: Alignment.bottomCenter,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 14, 16),
            child: ClipRSuperellipse(
              borderRadius: BorderRadius.circular(30),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 26, sigmaY: 26),
                child: GrassBagFresnelGlassSurface(
                  borderRadius: 30,
                  elevated: false,
                  paintTopSheen: false,
                  tintColor: sheetTint,
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                  child: Material(
                    type: MaterialType.transparency,
                    child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(
                        child: Container(
                          width: 36,
                          height: 4,
                          margin: const EdgeInsets.only(bottom: 11),
                          decoration: BoxDecoration(
                            color: isDark
                                ? Colors.white.withValues(alpha: 0.22)
                                : const Color(0xFF0E1E32).withValues(alpha: 0.16),
                            borderRadius: BorderRadius.circular(99),
                          ),
                        ),
                      ),
                      Row(
                        children: [
                          GrassBagFrostedIconBadge(
                            icon: CupertinoIcons.sparkles,
                            accent: tokens.primary,
                            size: 36,
                            borderRadius: 11,
                            iconSize: 17,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '用 AI 创建小程序',
                                  style: TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: -0.25,
                                    color: tokens.text,
                                  ),
                                ),
                                Text(
                                  supportsRpcTools
                                      ? '一句话描述想法，AI 自动设计、校验并热预览'
                                      : '当前内核不支持实时连接，将为你生成离线草案',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: tokens.text3,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      MiniAppAiBuilderSheetContent(
                        initialBrief: initialBrief,
                        initialShowSwatches: initialShowSwatches,
                        supportsRpcTools: supportsRpcTools,
                        kernelName: kernelName,
                        glassTier: GrassBagGlassTier.frosted,
                        hasExistingDraft: () => false,
                        onSubmitBrief: (_, __, ___) async => true,
                        onOpenManualEditor: (_) {},
                      ),
                    ],
                  ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

Widget _buildDesktopSheetScene({
  required bool isDark,
  required bool supportsRpcTools,
  required String kernelName,
  required MiniAppCreationBrief initialBrief,
}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    isDark ? Brightness.dark : Brightness.light,
  );
  final sheetTint = isDark
      ? const Color(0xFF171B24).withValues(alpha: 0.80)
      : Colors.white.withValues(alpha: 0.80);
  return Theme(
    data: tokens.toMaterialTheme().copyWith(
          textTheme: tokens.toMaterialTheme().textTheme.apply(
                fontFamily: 'HiraginoSansGB',
                fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
              ),
        ),
    child: Stack(
      fit: StackFit.expand,
      children: [
        const MiniAppsCenterPage(),
        ColoredBox(
          color: (isDark ? const Color(0xFF05070B) : const Color(0xFF0E1E32))
              .withValues(alpha: isDark ? 0.42 : 0.18),
        ),
        Center(
          child: SizedBox(
            width: 520,
            child: ClipRSuperellipse(
              borderRadius: BorderRadius.circular(28),
              child: BackdropFilter(
                filter: ui.ImageFilter.blur(sigmaX: 28, sigmaY: 28),
                child: GrassBagFresnelGlassSurface(
                  borderRadius: 28,
                  elevated: false,
                  paintTopSheen: false,
                  tintColor: sheetTint,
                  padding: const EdgeInsets.fromLTRB(20, 18, 20, 20),
                  child: Material(
                    type: MaterialType.transparency,
                    child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          GrassBagFrostedIconBadge(
                            icon: CupertinoIcons.sparkles,
                            accent: tokens.primary,
                            size: 38,
                            borderRadius: 12,
                            iconSize: 18,
                          ),
                          const SizedBox(width: 11),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '用 AI 创建小程序',
                                  style: TextStyle(
                                    fontSize: 17,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: -0.25,
                                    color: tokens.text,
                                  ),
                                ),
                                Text(
                                  supportsRpcTools
                                      ? '一句话描述想法，AI 自动设计、校验并热预览'
                                      : '当前内核不支持实时连接，将为你生成离线草案',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: tokens.text3,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      MiniAppAiBuilderSheetContent(
                        initialBrief: initialBrief,
                        initialShowSwatches: !supportsRpcTools ? false : true,
                        supportsRpcTools: supportsRpcTools,
                        kernelName: kernelName,
                        glassTier: GrassBagGlassTier.frosted,
                        hasExistingDraft: () => false,
                        onSubmitBrief: (_, __, ___) async => true,
                        onOpenManualEditor: (_) {},
                      ),
                    ],
                  ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}
