import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/common/preview_webview_pane.dart';
import 'package:grassbag/ui/settings/dsh_settings_sheets.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter/webview_flutter.dart';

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
          loader.addFont(Future<ByteData>.value(ByteData.sublistView(await f.readAsBytes())));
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

  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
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
  final pubCache = Directory('${Platform.environment['HOME'] ?? ''}/.pub-cache/hosted/pub.dev');
  if (pubCache.existsSync()) {
    for (final entry in pubCache.listSync()) {
      if (entry is Directory && entry.path.contains('cupertino_icons-')) {
        final ttf = '${entry.path}/assets/CupertinoIcons.ttf';
        if (File(ttf).existsSync()) {
          await tryLoad('packages/cupertino_icons/CupertinoIcons', [ttf]);
          await tryLoad('CupertinoIcons', [ttf]);
          break;
        }
      }
    }
  }
}

void _configureViewport(WidgetTester tester, {Size size = const Size(390, 740)}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
  addTearDown(tester.view.reset);
}

GrassBagController _makeController({required GrassBagGlassTier tier}) {
  final ctrl = GrassBagController();
  final codec = ctrl.state.kernel.providerCodec;
  final multiNs = codec.multiProviderNamespace;
  final officialNs = codec.builtinOfficialNamespace;
  // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
  ctrl.state = ctrl.state.copyWith(
    glassTier: tier,
    connectionPhase: ConnectionPhase.connected,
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
        id: 'google',
        name: 'Google Gemini',
        envRef: 'GEMINI_API_KEY',
        configured: false,
        modelsCount: 1,
        description: 'openai-completions',
        baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
        settingsNs: multiNs,
      ),
    ],
  );
  return ctrl;
}

Widget _wrapPage(
  Widget home, {
  required ProviderContainer container,
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
  GlobalKey? boundaryKey,
}) {
  final captureRealFonts = (Platform.environment['GB_R25_CAPTURE_DIR'] ?? '').trim().isNotEmpty;
  final base = GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  final theme = captureRealFonts
      ? base.copyWith(
          textTheme: base.textTheme.apply(
            fontFamily: 'SFPro',
            fontFamilyFallback: const ['HiraginoSansGB'],
          ),
          primaryTextTheme: base.primaryTextTheme.apply(
            fontFamily: 'SFPro',
            fontFamilyFallback: const ['HiraginoSansGB'],
          ),
        )
      : base;
  final app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        disableAnimations: true,
        highContrast: highContrast,
      ),
      child: GrassBagGlassTierScope(
        tier: tier,
        child: GlassAccessibilityScope(
          child: GrassBagGlobalToastHost(child: child ?? const SizedBox.shrink()),
        ),
      ),
    ),
    home: home,
  );
  return UncontrolledProviderScope(
    container: container,
    child: boundaryKey != null ? RepaintBoundary(key: boundaryKey, child: app) : app,
  );
}

Future<void> _maybeCapture(WidgetTester tester, GlobalKey key, String filename) async {
  final dir = Platform.environment['GB_R25_CAPTURE_DIR'];
  if (dir == null || dir.trim().isEmpty) return;
  await tester.runAsync(() async {
    final boundary = key.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final outDir = Directory(dir);
    if (!outDir.existsSync()) outDir.createSync(recursive: true);
    await File('${outDir.path}/$filename').writeAsBytes(data.buffer.asUint8List(), flush: true);
  });
}

ShapeDecoration _findShapeDecorationForText(WidgetTester tester, String text) {
  final textFinder = find.text(text);
  expect(textFinder, findsOneWidget);
  ShapeDecoration? found;
  tester.element(textFinder).visitAncestorElements((element) {
    final widget = element.widget;
    if (widget is DecoratedBox && widget.decoration is ShapeDecoration) {
      found = widget.decoration as ShapeDecoration;
      return false;
    }
    if (widget is Container && widget.decoration is ShapeDecoration) {
      found = widget.decoration! as ShapeDecoration;
      return false;
    }
    return true;
  });
  if (found != null) return found!;
  fail('No ShapeDecoration ancestor found for "$text"');
}

void _expectNoBoxDecorationBorderAll(WidgetTester tester, Finder root) {
  for (final c in tester.widgetList<Container>(
    find.descendant(of: root, matching: find.byType(Container)),
  )) {
    final dec = c.decoration;
    if (dec is BoxDecoration && dec.border is Border) {
      final b = dec.border! as Border;
      final isFourSided =
          b.top.width > 0 && b.right.width > 0 && b.bottom.width > 0 && b.left.width > 0;
      expect(isFourSided, isFalse, reason: 'Unexpected 4-sided BoxDecoration Border inside $root');
    }
  }
  for (final d in tester.widgetList<DecoratedBox>(
    find.descendant(of: root, matching: find.byType(DecoratedBox)),
  )) {
    final dec = d.decoration;
    if (dec is BoxDecoration && dec.border is Border) {
      final b = dec.border! as Border;
      final isFourSided =
          b.top.width > 0 && b.right.width > 0 && b.bottom.width > 0 && b.left.width > 0;
      expect(isFourSided, isFalse, reason: 'Unexpected 4-sided DecoratedBox Border inside $root');
    }
  }
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    if ((Platform.environment['GB_R25_CAPTURE_DIR'] ?? '').trim().isNotEmpty) {
      await _loadRealFontsIfAvailable();
    }
  });

  group('R25-B2 Preview WebView & Mermaid liquid glass', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      for (final tier in GrassBagGlassTier.values) {
        final label = '$mode/${tier.name}';

        testWidgets('HtmlWebPreviewPane & MermaidDiagramPreviewPane ($label)', (tester) async {
          _configureViewport(tester);
          final ctrl = _makeController(tier: tier);
          final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
          final paneKey = GlobalKey<HtmlWebPreviewPaneState>();
          final boundaryKey = GlobalKey();
          final opened = <String>[];
          final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

          final home = Builder(
            builder: (context) {
              final t = GrassBagTokens.of(context);
              return Scaffold(
                backgroundColor: t.bgSolid,
                body: SafeArea(
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '内嵌网页与 Mermaid 预览',
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: t.text,
                          ),
                        ),
                        const SizedBox(height: 10),
                        Container(
                          height: 255,
                          clipBehavior: Clip.antiAlias,
                          decoration: BoxDecoration(
                            color: t.cardSolid,
                            borderRadius: BorderRadius.circular(18),
                          ),
                          child: HtmlWebPreviewPane(
                            key: paneKey,
                            html:
                                '<title>GrassBag Preview</title><h1>Liquid Glass 27</h1><p>外链确认栏与无原生 WebView 降级提示条。</p>',
                            isDark: brightness == Brightness.dark,
                            onOpenExternalUrl: opened.add,
                          ),
                        ),
                        const SizedBox(height: 14),
                        Container(
                          height: 230,
                          clipBehavior: Clip.antiAlias,
                          decoration: BoxDecoration(
                            color: t.cardSolid,
                            borderRadius: BorderRadius.circular(18),
                          ),
                          child: MermaidDiagramPreviewPane(
                            source: '''flowchart LR
  A[用户消息] --> B[模型推理]
  B --> C[工具执行]
  C --> D[渲染预览]''',
                            interactive: false,
                            onTapFullscreen: () {},
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          );

          await tester.pumpWidget(
            _wrapPage(
              home,
              container: container,
              brightness: brightness,
              tier: tier,
              boundaryKey: boundaryKey,
            ),
          );
          await tester.pumpAndSettle();

          paneKey.currentState!.debugHandleNavigationRequest(
            const NavigationRequest(url: 'https://docs.example.org/guide', isMainFrame: true),
          );
          await tester.pumpAndSettle();

          _expectNoBoxDecorationBorderAll(tester, find.byType(HtmlWebPreviewPane));
          _expectNoBoxDecorationBorderAll(tester, find.byType(MermaidDiagramPreviewPane));

          // 1. 「外部打开」 uses superellipse neutral surface + 0.5dp hairline highlight (no primarySoft slab).
          final openBtnDec = _findShapeDecorationForText(tester, '外部打开');
          expect(openBtnDec.shape, isA<RoundedSuperellipseBorder>());
          expect((openBtnDec.shape as RoundedSuperellipseBorder).side.width, closeTo(0.5, 0.01));
          expect(openBtnDec.color, isNot(equals(tokens.primarySoft)));

          // 2. Fallback WebView banner uses borderless neutral recessed groove.
          final fallbackDec = _findShapeDecorationForText(
            tester,
            '当前环境未挂载原生 WebView，已展示 HTML 文本结构预览（可切换源码查看完整 HTML）',
          );
          expect(fallbackDec.shape, isA<RoundedSuperellipseBorder>());
          expect((fallbackDec.shape as RoundedSuperellipseBorder).side, BorderSide.none);
          expect(
            fallbackDec.color,
            isNot(equals(tokens.primarySoft.withValues(alpha: 0.45))),
          );

          // 3. Mermaid 「点击缩放浏览」 pill adapts cleanly across Liquid / Frosted / Solid.
          final hintText = find.text('点击缩放浏览');
          expect(hintText, findsOneWidget);
          final fresnelAncestors = tester.widgetList<GrassBagFresnelGlassSurface>(
            find.ancestor(of: hintText, matching: find.byType(GrassBagFresnelGlassSurface)),
          );
          if (tier == GrassBagGlassTier.solid) {
            expect(fresnelAncestors, isEmpty);
            final pillDec = _findShapeDecorationForText(tester, '点击缩放浏览');
            expect(pillDec.shape, isA<StadiumBorder>());
            expect(pillDec.color, brightness == Brightness.dark ? tokens.fill2 : tokens.cardSolid);
          } else {
            expect(fresnelAncestors.length, 1);
            expect(fresnelAncestors.single.isPill, isTrue);
            expect(fresnelAncestors.single.elevated, isFalse);
            expect(fresnelAncestors.single.paintTopSheen, tier == GrassBagGlassTier.liquid);
          }

          if (tier == GrassBagGlassTier.liquid) {
            await _maybeCapture(tester, boundaryKey, 'after_${mode}_preview.png');
          }

          // Verify interactive behavior remains intact.
          await tester.tap(find.text('外部打开'));
          await tester.pump();
          expect(opened, ['https://docs.example.org/guide']);

          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(seconds: 1));
        });
      }
    }

    testWidgets('High contrast mode gives explicit borders on preview surfaces', (tester) async {
      _configureViewport(tester);
      final ctrl = _makeController(tier: GrassBagGlassTier.liquid);
      final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
      final paneKey = GlobalKey<HtmlWebPreviewPaneState>();

      await tester.pumpWidget(
        _wrapPage(
          Scaffold(
            body: Column(
              children: [
                SizedBox(
                  height: 240,
                  child: HtmlWebPreviewPane(
                    key: paneKey,
                    html: '<p>High contrast</p>',
                    isDark: false,
                  ),
                ),
                SizedBox(
                  height: 200,
                  child: MermaidDiagramPreviewPane(
                    source: 'flowchart LR\n  A --> B',
                    interactive: false,
                    onTapFullscreen: () {},
                  ),
                ),
              ],
            ),
          ),
          container: container,
          brightness: Brightness.light,
          tier: GrassBagGlassTier.liquid,
          highContrast: true,
        ),
      );
      await tester.pumpAndSettle();
      paneKey.currentState!.debugHandleNavigationRequest(
        const NavigationRequest(url: 'https://example.com', isMainFrame: true),
      );
      await tester.pumpAndSettle();

      final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
      final openBtnShape =
          _findShapeDecorationForText(tester, '外部打开').shape as RoundedSuperellipseBorder;
      expect(openBtnShape.side.width, closeTo(1.0, 0.01));
      expect(openBtnShape.side.color, tokens.sepStrong);

      final fallbackShape = _findShapeDecorationForText(
        tester,
        '当前环境未挂载原生 WebView，已展示 HTML 文本结构预览（可切换源码查看完整 HTML）',
      ).shape as RoundedSuperellipseBorder;
      expect(fallbackShape.side.width, closeTo(1.0, 0.01));

      final hintShape = _findShapeDecorationForText(tester, '点击缩放浏览').shape as StadiumBorder;
      expect(hintShape.side.width, closeTo(1.0, 0.01));

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('R25-B2 DSH settings sheets liquid glass', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      for (final tier in GrassBagGlassTier.values) {
        final label = '$mode/${tier.name}';

        testWidgets('showProviderCredentialsSheet eliminates nested glass rim ($label)',
            (tester) async {
          _configureViewport(tester);
          final ctrl = _makeController(tier: tier);
          final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
          final boundaryKey = GlobalKey();
          final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

          await tester.pumpWidget(
            _wrapPage(
              Consumer(
                builder: (context, ref, _) => Scaffold(
                  backgroundColor: GrassBagTokens.of(context).bgSolid,
                  body: Center(
                    child: GestureDetector(
                      onTap: () => showProviderCredentialsSheet(context, ref),
                      child: const Text('OPEN_PROVIDERS'),
                    ),
                  ),
                ),
              ),
              container: container,
              brightness: brightness,
              tier: tier,
              boundaryKey: boundaryKey,
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('OPEN_PROVIDERS'));
          await tester.pumpAndSettle();

          final section = find.byType(GrassBagSheetSection);
          expect(section, findsOneWidget);
          // Only the outer GrassBagSheetSection holds GrassBagFresnelGlassSurface; trailing
          // 「编辑」/「配置」 pills are flat borderless StadiumBorder tonal wells (zero double rim).
          for (final pillText in [find.text('编辑').first, find.text('配置').first]) {
            final enclosingFresnel = tester.widgetList<GrassBagFresnelGlassSurface>(
              find.ancestor(of: pillText, matching: find.byType(GrassBagFresnelGlassSurface)),
            );
            expect(enclosingFresnel.length, 1);
          }

          final editPillDec = _findShapeDecorationForText(tester, '配置');
          expect(editPillDec.shape, isA<StadiumBorder>());
          expect((editPillDec.shape as StadiumBorder).side, BorderSide.none);
          if (tier == GrassBagGlassTier.solid) {
            expect(editPillDec.color, brightness == Brightness.dark ? tokens.fill2 : tokens.fill1);
          }

          if (tier == GrassBagGlassTier.liquid) {
            await _maybeCapture(tester, boundaryKey, 'after_${mode}_providers.png');
          }

          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(seconds: 1));
        });

        testWidgets('showConfigSyncSheet preview well has no hard border ($label)', (tester) async {
          _configureViewport(tester);
          final ctrl = _makeController(tier: tier);
          final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
          final boundaryKey = GlobalKey();
          final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

          await tester.pumpWidget(
            _wrapPage(
              Consumer(
                builder: (context, ref, _) => Scaffold(
                  backgroundColor: GrassBagTokens.of(context).bgSolid,
                  body: Center(
                    child: GestureDetector(
                      onTap: () => showConfigSyncSheet(context, ref),
                      child: const Text('OPEN_SYNC'),
                    ),
                  ),
                ),
              ),
              container: container,
              brightness: brightness,
              tier: tier,
              boundaryKey: boundaryKey,
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('OPEN_SYNC'));
          await tester.pumpAndSettle();

          final previewText = find.textContaining('合并模式预览：');
          expect(previewText, findsOneWidget);
          final shapeBox = tester
              .widgetList<Container>(
                find.ancestor(of: previewText, matching: find.byType(Container)),
              )
              .firstWhere((c) => c.decoration is ShapeDecoration)
              .decoration! as ShapeDecoration;
          expect(shapeBox.shape, isA<RoundedSuperellipseBorder>());
          expect((shapeBox.shape as RoundedSuperellipseBorder).side, BorderSide.none);
          if (tier == GrassBagGlassTier.solid) {
            expect(shapeBox.color, brightness == Brightness.dark ? tokens.fill2 : tokens.fill1);
          }

          if (tier == GrassBagGlassTier.liquid) {
            await _maybeCapture(tester, boundaryKey, 'after_${mode}_sync.png');
          }

          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(seconds: 1));
        });
      }
    }

    testWidgets('High contrast mode outlines provider capsules and sync preview well',
        (tester) async {
      _configureViewport(tester);
      final ctrl = _makeController(tier: GrassBagGlassTier.liquid);
      final container = ProviderContainer(overrides: [appProvider.overrideWith((_) => ctrl)]);
      final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);

      await tester.pumpWidget(
        _wrapPage(
          Consumer(
            builder: (context, ref, _) => Scaffold(
              body: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  GestureDetector(
                    onTap: () => showProviderCredentialsSheet(context, ref),
                    child: const Text('OPEN_PROVIDERS'),
                  ),
                  GestureDetector(
                    onTap: () => showConfigSyncSheet(context, ref),
                    child: const Text('OPEN_SYNC'),
                  ),
                ],
              ),
            ),
          ),
          container: container,
          brightness: Brightness.light,
          tier: GrassBagGlassTier.liquid,
          highContrast: true,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('OPEN_PROVIDERS'));
      await tester.pumpAndSettle();
      final cfgShape = _findShapeDecorationForText(tester, '配置').shape as StadiumBorder;
      expect(cfgShape.side.width, closeTo(0.9, 0.01));
      expect(cfgShape.side.color, tokens.sepStrong);

      Navigator.of(tester.element(find.byType(GrassBagSheetSection))).pop();
      await tester.pumpAndSettle();

      await tester.tap(find.text('OPEN_SYNC'));
      await tester.pumpAndSettle();
      final previewText = find.textContaining('合并模式预览：');
      final syncDec = tester
          .widgetList<Container>(
            find.ancestor(of: previewText, matching: find.byType(Container)),
          )
          .firstWhere((c) => c.decoration is ShapeDecoration)
          .decoration! as ShapeDecoration;
      expect((syncDec.shape as RoundedSuperellipseBorder).side.width, closeTo(1.0, 0.01));

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
