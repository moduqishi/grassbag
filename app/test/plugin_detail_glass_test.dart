import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/features/plugin_detail_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

Future<void> _loadRealFontsIfAvailable() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        try {
          final bytes = await f.readAsBytes();
          loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
          added = true;
        } catch (_) {}
      }
    }
    if (added) {
      try {
        await loader.load();
      } catch (_) {}
    }
  }

  const cjkTtf = '/System/Library/Fonts/Supplemental/Arial Unicode.ttf';
  await tryLoad('SFPro', [cjkTtf]);
  await tryLoad('HiraginoSansGB', [cjkTtf]);
  await tryLoad('FlutterTest', [cjkTtf]);
  await tryLoad('Roboto', [cjkTtf]);
  await tryLoad('.AppleSystemUIFont', [cjkTtf]);
  await tryLoad('CupertinoSystemText', [cjkTtf]);
  await tryLoad('CupertinoSystemDisplay', [cjkTtf]);
  await tryLoad('SF Mono', ['/System/Library/Fonts/SFNSMono.ttf', cjkTtf]);
  await tryLoad('monospace', ['/System/Library/Fonts/SFNSMono.ttf', cjkTtf]);

  String? cupertinoTtf;
  final pkgConfig = File('.dart_tool/package_config.json');
  if (pkgConfig.existsSync()) {
    try {
      final raw = jsonDecode(await pkgConfig.readAsString());
      if (raw is Map && raw['packages'] is List) {
        for (final entry in raw['packages'] as List) {
          if (entry is Map && entry['name'] == 'cupertino_icons') {
            final rootUri = entry['rootUri']?.toString();
            if (rootUri != null && rootUri.isNotEmpty) {
              final uri = Uri.parse(rootUri);
              final pkgDir = uri.scheme == 'file'
                  ? Directory.fromUri(uri)
                  : Directory(pkgConfig.parent.uri.resolve(rootUri).toFilePath());
              final candidate = '${pkgDir.path}/assets/CupertinoIcons.ttf';
              if (File(candidate).existsSync()) {
                cupertinoTtf = candidate;
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }
  if (cupertinoTtf != null) {
    await tryLoad('CupertinoIcons', [cupertinoTtf]);
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoTtf]);
  }
}

Future<void> _captureBoundaryPng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String path,
) async {
  await tester.runAsync(() async {
    final boundary =
        boundaryKey.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final file = File(path);
    if (!file.parent.existsSync()) file.parent.createSync(recursive: true);
    await file.writeAsBytes(data.buffer.asUint8List(), flush: true);
  });
}

double _contrastRatio(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final lighter = math.max(la, lb);
  final darker = math.min(la, lb);
  return (lighter + 0.05) / (darker + 0.05);
}

const _sampleReadme = '''
# 工作区洞察插件

提供实时文件索引、**符号引用图**与 `workspace.scan` 后台调度能力。

> 提示：在 Liquid / Frosted / Solid 三档材质下，引用块与代码块均采用微内凹清透容器，避免框套框与双描边割裂。

```json
{
  "plugin": "@acme/workspace-insights",
  "intervalSec": 30,
  "includeTests": false,
  "glassTier": "liquid"
}
```

- 支持按需激活独立侧边栏面板
- 支持查看运行阶段与单组件开关
- 更多说明请见 [文档中心](https://example.invalid/docs)

![架构示意图](./assets/architecture-missing.png)
''';

PluginItem _samplePlugin() => const PluginItem(
      id: '@acme/workspace-insights',
      name: '工作区洞察',
      desc: '提供轻量文件索引、代码符号关联分析与可视化依赖面板，帮助快速定位项目结构变化。',
      version: '1.4.2',
      latestVersion: '1.5.0',
      updateAvailable: true,
      enabled: true,
      official: true,
      removable: true,
      source: 'registry',
      updateKind: 'npm',
      hasClientUi: true,
      clientPlatform: 'web',
      clientSlots: ['sidebar.panel', 'plugins.bundle.config'],
      clientPanelIds: ['insights-panel'],
      clientSettingsSectionIds: ['insights-settings'],
      rows: [
        PluginRowItem(
          rowId: 'indexer',
          moduleName: '@acme/workspace-insights/indexer',
          title: '索引调度器',
          desc: '增量监听文件变化并更新内存索引',
          entryId: 'row-indexer',
          enabled: true,
          fiberPhase: 'active',
        ),
        PluginRowItem(
          rowId: 'analyzer',
          moduleName: '@acme/workspace-insights/analyzer',
          title: '依赖分析器',
          desc: '构建模块调用链与变更影响范围',
          entryId: 'row-analyzer',
          enabled: false,
          fiberPhase: 'pending',
        ),
      ],
    );

class _FakePluginDetailController extends GrassBagController {
  _FakePluginDetailController({
    required GrassBagGlassTier glassTier,
    required PluginItem plugin,
  }) : super() {
    final host = state.localHost.copyWith(online: true, bridged: true);
    state = state.copyWith(
      glassTier: glassTier,
      nativeStatusHydrated: true,
      hosts: [host],
      activeHostId: host.id,
      connectionPhase: ConnectionPhase.connected,
      plugins: [plugin],
    );
  }

  @override
  Future<void> refreshPluginsAndCordis({bool silent = false}) async {}

  @override
  Future<PluginBundleDetail> fetchPluginBundleDetail(
    String name, {
    bool refresh = false,
  }) async {
    return const PluginBundleDetail(
      status: 'found',
      origin: 'disk',
      path: 'README.md',
      markdown: _sampleReadme,
    );
  }

  @override
  Future<List<String>> listPluginVersions(String name, {String? registry}) async {
    return const ['1.4.2', '1.4.1', '1.3.0', '1.2.0'];
  }

  @override
  Future<Uint8List?> readPluginDetailAssetBytes({
    required String bundle,
    String document = 'README.md',
    required String path,
  }) async {
    return null;
  }
}

Widget _buildHarness({
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required PluginItem plugin,
  required GlobalKey boundaryKey,
  bool highContrast = false,
}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );
  return ProviderScope(
    overrides: [
      appProvider.overrideWith(
        (_) => _FakePluginDetailController(glassTier: tier, plugin: plugin),
      ),
    ],
    child: RepaintBoundary(
      key: boundaryKey,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: tokens.toMaterialTheme(),
        home: MediaQuery(
          data: MediaQueryData(
            size: const Size(390, 1460),
            devicePixelRatio: 1.0,
            highContrast: highContrast,
            padding: const EdgeInsets.only(top: 44, bottom: 24),
          ),
          child: PluginDetailPage(
            pluginId: plugin.id,
            initialPlugin: plugin,
          ),
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final captureDir = Platform.environment['GB_R23_B1_CAPTURE_DIR']?.trim() ?? '';
  final captureStage = Platform.environment['GB_R23_B1_STAGE']?.trim() ?? 'after';
  final isBeforeCapture = captureStage == 'before';

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  if (captureDir.isNotEmpty) {
    testWidgets('捕获 R23-B1 改前/改后效果图 ($captureStage)', (tester) async {
      await tester.runAsync(_loadRealFontsIfAvailable);
      tester.view.devicePixelRatio = 1.0;
      tester.view.physicalSize = const Size(390, 1460);
      addTearDown(tester.view.reset);

      final plugin = _samplePlugin();
      final configs = <(String name, Brightness brightness, GrassBagGlassTier tier)>[
        ('light_liquid', Brightness.light, GrassBagGlassTier.liquid),
        ('dark_liquid', Brightness.dark, GrassBagGlassTier.liquid),
        ('light_solid', Brightness.light, GrassBagGlassTier.solid),
        ('dark_solid', Brightness.dark, GrassBagGlassTier.solid),
      ];

      for (final cfg in configs) {
        final key = GlobalKey();
        await tester.pumpWidget(
          _buildHarness(
            brightness: cfg.$2,
            tier: cfg.$3,
            plugin: plugin,
            boundaryKey: key,
          ),
        );
        await tester.pumpAndSettle();

        // Expand versions section so version chips are also captured cleanly.
        final checkBtn = find.text('检查可用版本');
        if (checkBtn.evaluate().isNotEmpty) {
          await tester.tap(checkBtn);
          await tester.pumpAndSettle();
        }

        await _captureBoundaryPng(
          tester,
          key,
          '$captureDir/${captureStage}_${cfg.$1}.png',
        );
      }

      // Also capture a standard phone-height (390x844) scrolled view showing the floating header.
      tester.view.physicalSize = const Size(390, 844);
      for (final brightness in [Brightness.light, Brightness.dark]) {
        final key = GlobalKey();
        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              appProvider.overrideWith(
                (_) => _FakePluginDetailController(
                  glassTier: GrassBagGlassTier.liquid,
                  plugin: plugin,
                ),
              ),
            ],
            child: RepaintBoundary(
              key: key,
              child: MaterialApp(
                debugShowCheckedModeBanner: false,
                theme: tokens.toMaterialTheme(),
                home: MediaQuery(
                  data: const MediaQueryData(
                    size: Size(390, 844),
                    devicePixelRatio: 1.0,
                    padding: EdgeInsets.only(top: 44, bottom: 24),
                  ),
                  child: PluginDetailPage(
                    pluginId: plugin.id,
                    initialPlugin: plugin,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.drag(find.byType(CustomScrollView).first, const Offset(0, -460));
        await tester.pumpAndSettle();
        await _captureBoundaryPng(
          tester,
          key,
          '$captureDir/${captureStage}_${brightness.name}_scrolled_header.png',
        );
      }
    });
  }

  if (!isBeforeCapture) {
    for (final spec in [
      (label: 'liquid', tier: GrassBagGlassTier.liquid, hc: false),
      (label: 'frosted', tier: GrassBagGlassTier.frosted, hc: false),
      (label: 'solid', tier: GrassBagGlassTier.solid, hc: false),
      (label: 'highContrast', tier: GrassBagGlassTier.liquid, hc: true),
    ]) {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        testWidgets(
          'PluginDetailPage ${spec.label} (${brightness.name}): 保留悬浮顶栏、去框套框且无双描边',
          (tester) async {
            tester.view.devicePixelRatio = 1.0;
            tester.view.physicalSize = const Size(390, 1460);
            addTearDown(tester.view.reset);

            final plugin = _samplePlugin();
            final key = GlobalKey();
            await tester.pumpWidget(
              _buildHarness(
                brightness: brightness,
                tier: spec.tier,
                plugin: plugin,
                boundaryKey: key,
                highContrast: spec.hc,
              ),
            );
            await tester.pumpAndSettle();

            // Expand version switcher to validate version chip surfaces too.
            await tester.tap(find.text('检查可用版本'));
            await tester.pumpAndSettle();

            // 1. Floating liquid glass header must be preserved with refresh action.
            final headerFinder = find.byType(GrassBagUnifiedHeader);
            expect(headerFinder, findsOneWidget);
            final header = tester.widget<GrassBagUnifiedHeader>(headerFinder);
            expect(header.tier, equals(spec.tier));
            expect(header.title, equals(plugin.name));
            expect(find.byType(GrassBagScrollProgressHost), findsOneWidget);
            expect(find.byTooltip('刷新插件详情'), findsOneWidget);

            // 2. Zero raw BoxDecoration with borders anywhere inside PluginDetailPage
            //    (except Flutter's own Divider single-edge bottom hairline).
            final detailRoot = find.byType(PluginDetailPage);
            final containerElements = find
                .descendant(of: detailRoot, matching: find.byType(Container))
                .evaluate();
            for (final elem in containerElements) {
              final c = elem.widget as Container;
              final dec = c.decoration;
              if (dec is BoxDecoration && dec.border != null) {
                var isDividerHairline = false;
                elem.visitAncestorElements((ancestor) {
                  if (ancestor.widget is Divider) {
                    isDividerHairline = true;
                    return false;
                  }
                  return true;
                });
                final border = dec.border;
                final isBottomOnly = border is Border &&
                    border.top == BorderSide.none &&
                    border.left == BorderSide.none &&
                    border.right == BorderSide.none &&
                    border.bottom != BorderSide.none;
                expect(
                  isDividerHairline && isBottomOnly,
                  isTrue,
                  reason:
                      'PluginDetailPage (${spec.label}/${brightness.name}) 不应再残留 BoxDecoration 硬描边: $border',
                );
              }
            }

            // 3. Zero ClipRRect inside PluginReadmeMarkdownView (use continuous ClipRSuperellipse).
            expect(
              find.descendant(
                of: find.byType(PluginReadmeMarkdownView),
                matching: find.byType(ClipRRect),
              ),
              findsNothing,
            );

            // 4. Check README code block, blockquote, badges, and version chips nested inside GrassBagCard.
            final cardFinder = find.byType(GrassBagCard);
            expect(cardFinder, findsWidgets);

            if (spec.tier != GrassBagGlassTier.solid || spec.hc) {
              final innerWells = tester
                  .widgetList<GrassBagFresnelGlassSurface>(
                    find.descendant(
                      of: cardFinder,
                      matching: find.byType(GrassBagFresnelGlassSurface),
                    ),
                  )
                  .where((w) => w.innerWell)
                  .toList();
              expect(
                innerWells.length,
                greaterThanOrEqualTo(10),
                reason: '徽章、版本标签、README 代码块/引用块/图片占位应统一为 innerWell 玻璃面',
              );
              for (final w in innerWells) {
                expect(w.elevated, isFalse);
                expect(w.paintTopSheen, isFalse);
              }
            } else {
              // Solid tier (non-high-contrast): zero border leakage inside GrassBagCard.
              final readmeDecorations = tester.widgetList<DecoratedBox>(
                find.descendant(
                  of: find.byType(PluginReadmeMarkdownView),
                  matching: find.byType(DecoratedBox),
                ),
              );
              for (final db in readmeDecorations) {
                final dec = db.decoration;
                if (dec is ShapeDecoration) {
                  final shape = dec.shape;
                  if (shape is RoundedSuperellipseBorder) {
                    expect(
                      shape.side,
                      equals(BorderSide.none),
                      reason: 'Solid 模式下 README 内凹块不应再泄漏第二层外描边',
                    );
                  } else if (shape is StadiumBorder) {
                    expect(
                      shape.side,
                      equals(BorderSide.none),
                      reason: 'Solid 模式下胶囊强调条或标签不应泄漏外描边',
                    );
                  }
                }
              }

              // Version chips in Solid mode must also be borderless inside GrassBagCard.
              final currentVersionText = find.text('v1.4.2 (当前)');
              expect(currentVersionText, findsOneWidget);
              final versionBox = tester.widget<DecoratedBox>(
                find
                    .ancestor(
                      of: currentVersionText,
                      matching: find.byType(DecoratedBox),
                    )
                    .first,
              );
              final versionDec = versionBox.decoration as ShapeDecoration;
              expect(
                (versionDec.shape as RoundedSuperellipseBorder).side,
                equals(BorderSide.none),
              );
            }

            // 5. Readability contrast check for README code block & primary version chip.
            final tokens = GrassBagTokens.resolve(
              GrassBagAccent.teal,
              brightness,
              highContrast: spec.hc,
            );
            expect(
              _contrastRatio(tokens.codeFg, tokens.codeBg),
              greaterThanOrEqualTo(7.0),
              reason: 'README 代码块文本与底色对比度应达到 AAA 级 (>=7.0)',
            );
            expect(
              _contrastRatio(tokens.onPrimary, tokens.primary),
              greaterThanOrEqualTo(4.5),
              reason: '当前版本高亮标签文本对比度应达到 AA 级 (>=4.5)',
            );

            // Clean unmount.
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(milliseconds: 50));
          },
        );
      }
    }
  }
}
