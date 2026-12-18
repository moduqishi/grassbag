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
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/settings/model_config_view.dart';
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

  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('ArialUnicode', [
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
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

/// Delegating [AgentKernelPort] overriding [descriptor] to verify
/// `model_config_view.dart` reads runtime identity dynamically with zero
/// hardcoded DSH copy.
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
  }) {
    if (saving) return '正在写入 ${_descriptor.effectiveShortName}…';
    return dirty ? '$submitLabel（有未保存改动）' : submitLabel;
  }

  @override
  String formatSaveErrorTitle() =>
      '写入 ${_descriptor.effectiveShortName} 配置失败（修改已保留）';

  @override
  String formatDeleteEntryMessage() =>
      '移除该配置条目后，点击底部保存按钮将同步写入当前 ${_descriptor.effectiveShortName} 主机。';
}

GrassBagController _makeConnectedCatalogController() {
  final ctrl = GrassBagController();
  ctrl.setGlassTier(GrassBagGlassTier.frosted);
  final codec = ctrl.state.kernel.providerCodec;
  final multiNs = codec.multiProviderNamespace;
  final officialNs = codec.builtinOfficialNamespace;

  // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
  ctrl.state = ctrl.state.copyWith(
    connectionPhase: ConnectionPhase.connected,
    activeModelProvider: 'deepseek',
    activeModelId: 'deepseek-reasoner',
    modelName: 'DeepSeek Reasoner',
    modelShort: 'DeepSeek R1',
    modelEffort: '高',
    modelEffortId: 'high',
    routableProviders: const ['deepseek', 'openai', 'anthropic'],
    providerCredentials: [
      ProviderCredentialItem(
        id: 'deepseek',
        name: 'DeepSeek 官方',
        envRef: 'DEEPSEEK_API_KEY',
        configured: true,
        modelsCount: 2,
        description: 'openai-completions',
        baseUrl: 'https://api.deepseek.com',
        settingsNs: officialNs,
      ),
      ProviderCredentialItem(
        id: 'openai',
        name: 'OpenAI',
        envRef: 'OPENAI_API_KEY',
        configured: true,
        modelsCount: 3,
        description: 'openai-responses',
        baseUrl: 'https://api.openai.com/v1',
        settingsNs: multiNs,
      ),
      ProviderCredentialItem(
        id: 'anthropic',
        name: 'Anthropic Claude',
        envRef: 'ANTHROPIC_API_KEY',
        configured: true,
        modelsCount: 2,
        description: 'anthropic-messages',
        baseUrl: 'https://api.anthropic.com',
        settingsNs: multiNs,
      ),
      ProviderCredentialItem(
        id: 'google',
        name: 'Google Gemini',
        envRef: 'GEMINI_API_KEY',
        configured: false,
        modelsCount: 1,
        description: 'openai-completions',
        baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
        settingsNs: multiNs,
      ),
      ProviderCredentialItem(
        id: 'groq',
        name: 'Groq',
        envRef: 'GROQ_API_KEY',
        configured: false,
        modelsCount: 0,
        description: 'openai-completions',
        baseUrl: 'https://api.groq.com/openai/v1',
        settingsNs: multiNs,
      ),
    ],
    modelGroups: const [
      ModelCatalogGroup(
        id: 'deepseek',
        name: 'DeepSeek 官方',
        models: [
          ModelCatalogEntry(
            id: 'deepseek-reasoner',
            name: 'DeepSeek Reasoner',
            providerId: 'deepseek',
            providerName: 'DeepSeek 官方',
            contextWindow: 128000,
            maxTokens: 32768,
            efforts: [
              ModelEffortOption(id: 'low', name: '低'),
              ModelEffortOption(id: 'medium', name: '中'),
              ModelEffortOption(id: 'high', name: '高'),
            ],
            defaultEffort: 'high',
          ),
          ModelCatalogEntry(
            id: 'deepseek-chat',
            name: 'DeepSeek V3.2',
            providerId: 'deepseek',
            providerName: 'DeepSeek 官方',
            contextWindow: 128000,
            maxTokens: 16384,
          ),
        ],
      ),
      ModelCatalogGroup(
        id: 'openai',
        name: 'OpenAI',
        models: [
          ModelCatalogEntry(
            id: 'gpt-5',
            name: 'GPT-5',
            providerId: 'openai',
            providerName: 'OpenAI',
            contextWindow: 400000,
            maxTokens: 32768,
            efforts: [
              ModelEffortOption(id: 'low', name: '低'),
              ModelEffortOption(id: 'medium', name: '中'),
              ModelEffortOption(id: 'high', name: '高'),
            ],
            defaultEffort: 'medium',
            inputModalities: ['text', 'image'],
          ),
          ModelCatalogEntry(
            id: 'o3',
            name: 'o3',
            providerId: 'openai',
            providerName: 'OpenAI',
            contextWindow: 200000,
            maxTokens: 32768,
            efforts: [
              ModelEffortOption(id: 'medium', name: '中'),
              ModelEffortOption(id: 'high', name: '高'),
            ],
            defaultEffort: 'high',
          ),
          ModelCatalogEntry(
            id: 'gpt-4.1-mini',
            name: 'GPT-4.1 Mini',
            providerId: 'openai',
            providerName: 'OpenAI',
            contextWindow: 1000000,
            maxTokens: 32768,
            inputModalities: ['text', 'image'],
          ),
        ],
      ),
      ModelCatalogGroup(
        id: 'anthropic',
        name: 'Anthropic Claude',
        models: [
          ModelCatalogEntry(
            id: 'claude-sonnet-4-5',
            name: 'Claude Sonnet 4.5',
            providerId: 'anthropic',
            providerName: 'Anthropic Claude',
            contextWindow: 200000,
            maxTokens: 16384,
            efforts: [
              ModelEffortOption(id: 'low', name: '低'),
              ModelEffortOption(id: 'high', name: '高'),
            ],
            defaultEffort: 'high',
            inputModalities: ['text', 'image'],
          ),
          ModelCatalogEntry(
            id: 'claude-opus-4-5',
            name: 'Claude Opus 4.5',
            providerId: 'anthropic',
            providerName: 'Anthropic Claude',
            contextWindow: 200000,
            maxTokens: 32768,
            efforts: [
              ModelEffortOption(id: 'medium', name: '中'),
              ModelEffortOption(id: 'high', name: '高'),
            ],
            defaultEffort: 'high',
            inputModalities: ['text', 'image'],
          ),
        ],
      ),
      ModelCatalogGroup(
        id: 'google',
        name: 'Google Gemini',
        models: [
          ModelCatalogEntry(
            id: 'gemini-2.5-pro',
            name: 'Gemini 2.5 Pro',
            providerId: 'google',
            providerName: 'Google Gemini',
            contextWindow: 1000000,
            maxTokens: 65536,
            efforts: [
              ModelEffortOption(id: 'low', name: '低'),
              ModelEffortOption(id: 'high', name: '高'),
            ],
            defaultEffort: 'high',
            inputModalities: ['text', 'image'],
          ),
        ],
      ),
    ],
  );
  return ctrl;
}

Widget _wrapModelConfigPage({
  required ProviderContainer container,
  required GlobalKey boundaryKey,
  required Brightness brightness,
  VoidCallback? onOpenHostSettings,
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
              tier: GrassBagGlassTier.frosted,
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
          home: GrassBagGlassPage(
            child: Scaffold(
              backgroundColor: Colors.transparent,
              body: SafeArea(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
                      child: Builder(
                        builder: (ctx) {
                          final t = GrassBagTokens.of(ctx);
                          return Row(
                            children: [
                              Icon(CupertinoIcons.chevron_back,
                                  size: 18, color: t.text2),
                              const SizedBox(width: 8),
                              Text(
                                '模型与密钥',
                                style: TextStyle(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w600,
                                  letterSpacing: -0.3,
                                  color: t.text,
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                    Expanded(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                        child: DshModelConfigView(
                          onOpenHostSettings: onOpenHostSettings ?? () {},
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void _expectCleanSingleLayerGlass(WidgetTester tester) {
  final surfaces = tester.widgetList<GrassBagFresnelGlassSurface>(
    find.byType(GrassBagFresnelGlassSurface),
  );
  for (final s in surfaces) {
    expect(s.elevated, isFalse, reason: 'Outer glass platter must not cast dirty shadows');
    expect(s.paintTopSheen, isFalse, reason: 'Outer glass platter must not paint top skeuomorphic sheen');
    expect(s.innerWell, isFalse, reason: 'Inner wells must not use nested GrassBagFresnelGlassSurface');
  }
  // Strictly zero glass-on-glass nesting: no GrassBagFresnelGlassSurface inside another.
  expect(
    find.descendant(
      of: find.byType(GrassBagFresnelGlassSurface),
      matching: find.byType(GrassBagFresnelGlassSurface),
    ),
    findsNothing,
  );
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagController.disableAutoAppUpdateCheck = true;
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  group('R5-U7 ModelConfigView iOS 27 flat-translucent polish & DSH zero-hardcode', () {
    testWidgets('Light mode: providers list & frameless 70dp empty state with zero nested glass',
        (tester) async {
      _configureViewport(tester, const Size(390, 844));
      final tag = Platform.environment['GB_SCREENSHOT_TAG'] ?? 'after';

      // 1. Light connected providers & active model hero
      final c1 = ProviderContainer(
        overrides: [
          appProvider.overrideWith((_) => _makeConnectedCatalogController()),
        ],
      );
      addTearDown(c1.dispose);
      final k1 = GlobalKey();
      await tester.pumpWidget(
        _wrapModelConfigPage(
          container: c1,
          boundaryKey: k1,
          brightness: Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('DeepSeek Reasoner'), findsOneWidget);
      expect(find.text('已启用渠道 (3)'), findsOneWidget);
      _expectCleanSingleLayerGlass(tester);
      expect(find.byType(GrassBagEmptyStateCard), findsNothing);
      await _maybeSaveScreenshot(tester, k1, '${tag}_models_light_list.png');

      // 2. Light connected empty models tab -> frameless 70dp empty hero
      final c2 = ProviderContainer(
        overrides: [
          appProvider.overrideWith((_) {
            final ctrl = GrassBagController();
            ctrl.setGlassTier(GrassBagGlassTier.frosted);
            // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
            ctrl.state = ctrl.state.copyWith(
              connectionPhase: ConnectionPhase.connected,
              modelGroups: const [],
              providerCredentials: const [],
            );
            return ctrl;
          }),
        ],
      );
      addTearDown(c2.dispose);
      final k2 = GlobalKey();
      await tester.pumpWidget(
        _wrapModelConfigPage(
          container: c2,
          boundaryKey: k2,
          brightness: Brightness.light,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('model-config-empty-hero-badge')), findsOneWidget);
      expect(tester.getSize(find.byKey(const ValueKey('model-config-empty-hero-badge'))),
          const Size(70, 70));

      await tester.tap(find.textContaining('全部模型'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(GrassBagEmptyStateCard), findsNothing);
      _expectCleanSingleLayerGlass(tester);
      final emptyBadge = find.byKey(const ValueKey('model-config-all-models-empty-badge'));
      expect(emptyBadge, findsOneWidget);
      expect(tester.getSize(emptyBadge), const Size(70, 70));
      expect(find.text('暂未加载到可用模型'), findsOneWidget);
      await _maybeSaveScreenshot(tester, k2, '${tag}_models_light_empty.png');
    });

    testWidgets('Dark mode: providers list & all models badge hierarchy with zero nested glass',
        (tester) async {
      _configureViewport(tester, const Size(390, 844));
      final tag = Platform.environment['GB_SCREENSHOT_TAG'] ?? 'after';

      final c = ProviderContainer(
        overrides: [
          appProvider.overrideWith((_) => _makeConnectedCatalogController()),
        ],
      );
      addTearDown(c.dispose);
      final k = GlobalKey();
      await tester.pumpWidget(
        _wrapModelConfigPage(
          container: c,
          boundaryKey: k,
          brightness: Brightness.dark,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      _expectCleanSingleLayerGlass(tester);
      await _maybeSaveScreenshot(tester, k, '${tag}_models_dark_providers.png');

      await tester.tap(find.textContaining('全部模型'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      _expectCleanSingleLayerGlass(tester);
      expect(find.byType(GrassBagEmptyStateCard), findsNothing);
      expect(find.text('GPT-5'), findsOneWidget);
      expect(find.text('400K'), findsOneWidget);
      await _maybeSaveScreenshot(tester, k, '${tag}_models_dark_all.png');
    });

    testWidgets('Dark mode: offline frameless 70dp floating empty hero & add provider grid',
        (tester) async {
      _configureViewport(tester, const Size(390, 844));
      final tag = Platform.environment['GB_SCREENSHOT_TAG'] ?? 'after';

      final c = ProviderContainer(
        overrides: [
          appProvider.overrideWith((_) {
            final ctrl = GrassBagController();
            ctrl.setGlassTier(GrassBagGlassTier.frosted);
            // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
            ctrl.state = ctrl.state.copyWith(
              connectionPhase: ConnectionPhase.disconnected,
              modelGroups: const [],
              providerCredentials: const [],
            );
            return ctrl;
          }),
        ],
      );
      addTearDown(c.dispose);
      final k = GlobalKey();
      await tester.pumpWidget(
        _wrapModelConfigPage(
          container: c,
          boundaryKey: k,
          brightness: Brightness.dark,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(GrassBagEmptyStateCard), findsNothing);
      _expectCleanSingleLayerGlass(tester);
      final offlineBadge = find.byKey(const ValueKey('model-config-offline-hero-badge'));
      expect(offlineBadge, findsOneWidget);
      expect(tester.getSize(offlineBadge), const Size(70, 70));
      expect(find.text('尚未配置可用模型'), findsOneWidget);
      expect(find.text('快捷添加渠道 / 自定义中转站'), findsOneWidget);
      await _maybeSaveScreenshot(tester, k, '${tag}_offline_add_dark.png');

      await tester.tap(find.textContaining('全部模型'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(GrassBagEmptyStateCard), findsNothing);
      _expectCleanSingleLayerGlass(tester);
      final emptyTabBadge = find.byKey(const ValueKey('model-config-all-models-empty-badge'));
      expect(emptyTabBadge, findsOneWidget);
      expect(tester.getSize(emptyTabBadge), const Size(70, 70));
      await _maybeSaveScreenshot(tester, k, '${tag}_offline_empty_tab_dark.png');
    });

    testWidgets('Hydrating loading state uses native CupertinoActivityIndicator with no bar/skeleton',
        (tester) async {
      _configureViewport(tester, const Size(390, 844));
      final c = ProviderContainer(
        overrides: [
          appProvider.overrideWith((_) {
            final ctrl = GrassBagController();
            ctrl.setGlassTier(GrassBagGlassTier.frosted);
            // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
            ctrl.state = ctrl.state.copyWith(
              connectionPhase: ConnectionPhase.connected,
              hydratingDomains: true,
              modelGroups: const [],
              providerCredentials: const [],
            );
            return ctrl;
          }),
        ],
      );
      addTearDown(c.dispose);
      final k = GlobalKey();
      await tester.pumpWidget(
        _wrapModelConfigPage(
          container: c,
          boundaryKey: k,
          brightness: Brightness.dark,
        ),
      );
      await tester.pump(const Duration(milliseconds: 220));
      expect(tester.takeException(), isNull);
      expect(find.byType(CupertinoActivityIndicator), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.text('正在同步模型目录…'), findsOneWidget);
    });

    testWidgets('Dynamic KernelRuntimeDescriptor replaces all DSH copy across offline & editor flows',
        (tester) async {
      _configureViewport(tester, const Size(390, 844));
      final customKernel = _CustomDescriptorKernel(
        kDefaultAgentKernel,
        const KernelRuntimeDescriptor(
          kernelId: 'nova',
          displayName: 'NovaCore Engine',
          shortName: 'NovaCore',
          configPathHint: '~/.novacore/config.yml',
          installGuide: 'npm i -g @nova/core',
        ),
      );
      final multiNs = customKernel.providerCodec.multiProviderNamespace;
      final c = ProviderContainer(
        overrides: [
          appProvider.overrideWith((_) {
            final ctrl = GrassBagController();
            ctrl.setGlassTier(GrassBagGlassTier.frosted);
            // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
            ctrl.state = ctrl.state.copyWith(
              kernel: customKernel,
              connectionPhase: ConnectionPhase.disconnected,
              modelGroups: const [],
              providerCredentials: [
                ProviderCredentialItem(
                  id: 'openai',
                  name: 'OpenAI',
                  envRef: 'OPENAI_API_KEY',
                  configured: true,
                  isBuiltin: true,
                  modelsCount: 1,
                  description: 'openai-responses',
                  baseUrl: 'https://api.openai.com/v1',
                  settingsNs: multiNs,
                ),
              ],
              dshNamespaces: [
                DshSettingsNamespace(
                  ns: multiNs,
                  title: 'Multi Providers',
                  group: 'models',
                  subtitle: '',
                  schema: const {},
                  value: const {
                    'providers': {
                      'openai': {
                        'api': 'openai-responses',
                        'baseURL': 'https://api.openai.com/v1',
                        'apiKeyEnv': 'OPENAI_API_KEY',
                      },
                    },
                  },
                ),
              ],
            );
            return ctrl;
          }),
        ],
      );
      addTearDown(c.dispose);
      final k = GlobalKey();
      await tester.pumpWidget(
        _wrapModelConfigPage(
          container: c,
          boundaryKey: k,
          brightness: Brightness.dark,
        ),
      );
      await tester.pumpAndSettle();

      // Offline hero uses dynamic kernel shortName, zero 'DSH'
      expect(find.text('等待连接 NovaCore 核心'), findsOneWidget);
      expect(find.text('模型与密钥由连接的 NovaCore 主机统一管理。'), findsOneWidget);
      expect(find.textContaining('DSH'), findsNothing);

      // Built-in provider editor reset button uses dynamic kernel shortName
      await tester.ensureVisible(find.text('OpenAI').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('OpenAI').first);
      await tester.pumpAndSettle();
      expect(find.text('重置为 NovaCore 默认渠道配置'), findsOneWidget);
      expect(find.textContaining('DSH'), findsNothing);
      await tester.tap(find.byIcon(CupertinoIcons.xmark).first);
      await tester.pumpAndSettle();

      // All models empty tab uses dynamic kernel shortName, zero 'DSH'
      await tester.tap(find.textContaining('全部模型'));
      await tester.pumpAndSettle();
      expect(find.text('尚未连接到 NovaCore 主机'), findsOneWidget);
      expect(find.text('连接运行中的 NovaCore 主机后将自动同步全部可用模型目录。'), findsOneWidget);
      expect(find.textContaining('DSH'), findsNothing);
    });

    test('Static guard: model_config_view.dart has zero nested innerWell Fresnel glass, zero GrassBagEmptyStateCard, and zero hardcoded DSH copy',
        () {
      final direct = File('lib/ui/settings/model_config_view.dart');
      final fromRoot = File('app/lib/ui/settings/model_config_view.dart');
      final file = direct.existsSync() ? direct : fromRoot;
      expect(file.existsSync(), isTrue);
      final src = file.readAsStringSync();

      // Only the single outer platter primitive uses GrassBagFresnelGlassSurface(elevated: false, paintTopSheen: false)
      expect(RegExp(r'GrassBagFresnelGlassSurface\(').allMatches(src).length, 1);
      expect(src.contains('innerWell: true'), isFalse);
      expect(src.contains('GrassBagEmptyStateCard'), isFalse);
      expect(src.contains('等待连接 DSH'), isFalse);
      expect(src.contains('连接的 DSH 主机'), isFalse);
      expect(src.contains('尚未连接到 DSH'), isFalse);
      expect(src.contains('恢复 DSH 默认'), isFalse);
      expect(src.contains('重置为 DSH 默认'), isFalse);
      expect(src.contains('尚未写入 DSH'), isFalse);
      expect(src.contains('正在写入 DSH'), isFalse);
    });
  });
}
