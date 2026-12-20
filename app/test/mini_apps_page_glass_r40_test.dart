import 'dart:convert';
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
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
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

  const cjk = [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ];
  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', cjk);
  await tryLoad('Hiragino Sans GB', cjk);
  await tryLoad('Songti SC', [
    '/System/Library/Fonts/Supplemental/Songti.ttc',
    ...cjk,
  ]);
  await tryLoad('Georgia', [
    '/System/Library/Fonts/Supplemental/Georgia.ttf',
    ...cjk,
  ]);
  await tryLoad('ArialUnicode', [
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('FlutterTest', cjk);
  await tryLoad('Roboto', cjk);
  await tryLoad('SF Mono', ['/System/Library/Fonts/SFNSMono.ttf', ...cjk]);
  await tryLoad('monospace', ['/System/Library/Fonts/SFNSMono.ttf', ...cjk]);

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
              if (File(candidate).existsSync()) cupertinoTtf = candidate;
            }
            break;
          }
        }
      }
    } catch (_) {}
  }
  if (cupertinoTtf != null) {
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoTtf]);
    await tryLoad('CupertinoIcons', [cupertinoTtf]);
  }
}

Future<void> _savePng(
  WidgetTester tester,
  GlobalKey key,
  String path, {
  double pixelRatio = 2.0,
}) async {
  await tester.runAsync(() async {
    final boundary =
        key.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: pixelRatio);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (bytes == null) return;
    final out = File(path);
    out.parent.createSync(recursive: true);
    await out.writeAsBytes(bytes.buffer.asUint8List());
  });
}

bool _isPureNeutral(Color c) {
  final r = (c.r * 255).round();
  final g = (c.g * 255).round();
  final b = (c.b * 255).round();
  return r == g && g == b;
}

Widget _wrapHarness({
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required Widget home,
  ProviderContainer? container,
  GlobalKey? boundaryKey,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool useRealFonts = false,
}) {
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );
  final baseTheme = tokens.toMaterialTheme();
  final theme = useRealFonts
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

  Widget app = GrassBagUiAdapterScope(
    backend: FlutterImpellerUiBackend.instance,
    child: MaterialApp(
      key: ValueKey(
        'r40-app-${brightness.name}-${tier.name}-$highContrast-$reduceTransparency',
      ),
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (context, child) {
        final mq = MediaQuery.of(context);
        Widget body = MediaQuery(
          data: mq.copyWith(
            highContrast: highContrast,
            padding: const EdgeInsets.only(top: 44, bottom: 28),
            viewPadding: const EdgeInsets.only(top: 44, bottom: 28),
          ),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: GlassAccessibilityScope(
              reduceTransparency: reduceTransparency,
              child: child ?? const SizedBox.shrink(),
            ),
          ),
        );
        if (useRealFonts) {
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
  );

  if (container != null) {
    app = UncontrolledProviderScope(container: container, child: app);
  } else {
    app = ProviderScope(child: app);
  }

  if (boundaryKey != null) {
    return RepaintBoundary(key: boundaryKey, child: app);
  }
  return app;
}

class _BuilderSheetLauncher extends StatefulWidget {
  const _BuilderSheetLauncher({required this.tier});

  final GrassBagGlassTier tier;

  @override
  State<_BuilderSheetLauncher> createState() => _BuilderSheetLauncherState();
}

class _BuilderSheetLauncherState extends State<_BuilderSheetLauncher> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      showGrassBagSheet<void>(
        context,
        title: '用 AI 创建小程序',
        subtitle: '一句话描述想法，AI 自动设计、校验并热预览',
        icon: CupertinoIcons.sparkles,
        bodyBuilder: (_) => MiniAppAiBuilderSheetContent(
          glassTier: widget.tier,
          initialBrief: const MiniAppCreationBrief(
            goal: '做一个极简每日习惯打卡小程序，记录连续天数与本周趋势。',
            formFactor: 'multiTabApp',
            themePreset: MiniAppThemePreset.liquidGlass,
          ),
          initialShowSwatches: true,
          hasExistingDraft: () => false,
          onSubmitBrief: (_, __, ___) async => true,
          onOpenManualEditor: (_) {},
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return Scaffold(
      backgroundColor:
          t.isDark ? const Color(0xFF0A0C10) : const Color(0xFFF2F2F7),
      body: const SizedBox.expand(),
    );
  }
}

void main() {
  const captureDir = String.fromEnvironment('R40_CAPTURE_DIR');
  const captureStage = String.fromEnvironment('R40_CAPTURE_STAGE');
  final isCaptureOnly = captureDir.isNotEmpty;
  final isBeforeCapture = captureStage == 'before';

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await GbMiniAppRegistry.instance.ensureLoaded();
    await GbMiniAppSkillRegistry.instance.ensureLoaded();
    await GbMiniAppPermissionManager.instance.ensureLoaded();
  });

  testWidgets('R40 MiniAppsCenterPage 2x capture (light/dark/a11y)', (tester) async {
    if (!isCaptureOnly) return;
    await tester.runAsync(_loadRealFontsIfAvailable);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final stage = captureStage.isEmpty ? 'after' : captureStage;
    final cases = <({
      String tag,
      Brightness brightness,
      bool reduceTransparency,
      bool highContrast,
    })>[
      (tag: 'light', brightness: Brightness.light, reduceTransparency: false, highContrast: false),
      (tag: 'dark', brightness: Brightness.dark, reduceTransparency: false, highContrast: false),
      (tag: 'light_rt', brightness: Brightness.light, reduceTransparency: true, highContrast: false),
      (tag: 'dark_rt', brightness: Brightness.dark, reduceTransparency: true, highContrast: false),
    ];

    for (final c in cases) {
      final container = ProviderContainer();
      final ctrl = container.read(appProvider.notifier);
      ctrl.state = ctrl.state.copyWith(glassTier: GrassBagGlassTier.liquid);
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapHarness(
          brightness: c.brightness,
          tier: GrassBagGlassTier.liquid,
          reduceTransparency: c.reduceTransparency,
          highContrast: c.highContrast,
          container: container,
          boundaryKey: key,
          useRealFonts: true,
          home: const MiniAppsCenterPage(),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 280));
      expect(tester.takeException(), isNull);
      await _savePng(
        tester,
        key,
        '$captureDir/miniapps_${stage}_${c.tag}.png',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
    }
  });

  testWidgets('R40 MiniAppAiBuilderSheetContent 2x capture (light/dark/a11y)', (tester) async {
    if (!isCaptureOnly) return;
    await tester.runAsync(_loadRealFontsIfAvailable);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final stage = captureStage.isEmpty ? 'after' : captureStage;
    final cases = <({
      String tag,
      Brightness brightness,
      bool reduceTransparency,
      bool highContrast,
    })>[
      (tag: 'light', brightness: Brightness.light, reduceTransparency: false, highContrast: false),
      (tag: 'dark', brightness: Brightness.dark, reduceTransparency: false, highContrast: false),
      (tag: 'light_rt', brightness: Brightness.light, reduceTransparency: true, highContrast: false),
      (tag: 'dark_rt', brightness: Brightness.dark, reduceTransparency: true, highContrast: false),
    ];

    for (final c in cases) {
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapHarness(
          brightness: c.brightness,
          tier: GrassBagGlassTier.liquid,
          reduceTransparency: c.reduceTransparency,
          highContrast: c.highContrast,
          boundaryKey: key,
          useRealFonts: true,
          home: const _BuilderSheetLauncher(tier: GrassBagGlassTier.liquid),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));
      expect(tester.takeException(), isNull);
      await _savePng(
        tester,
        key,
        '$captureDir/builder_${stage}_${c.tag}.png',
      );
      Navigator.of(tester.element(find.byType(_BuilderSheetLauncher))).pop();
      await tester.pumpAndSettle();
    }
  });

  testWidgets('MiniAppsCenterPage 三档材质纯中性色与 reduceTransparency 实底降级', (tester) async {
    if (isBeforeCapture) return;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in Brightness.values) {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = ctrl.state.copyWith(glassTier: tier);
        await tester.pumpWidget(
          _wrapHarness(
            brightness: brightness,
            tier: tier,
            container: container,
            home: const MiniAppsCenterPage(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(tester.takeException(), isNull);
        expect(find.byType(GrassBagUnifiedHeader), findsOneWidget);

        // Studio divider must use pure neutral color (no cool blue-gray 0E1E32).
        final studioDivider = tester.widget<Divider>(find.byType(Divider).first);
        expect(studioDivider.color, isNotNull);
        expect(_isPureNeutral(studioDivider.color!), isTrue);

        // Outside reduceTransparency/highContrast, StadiumBorder pills stay borderless.
        for (final el in find.byType(Container).evaluate()) {
          final dec = (el.widget as Container).decoration;
          if (dec is ShapeDecoration && dec.shape is StadiumBorder) {
            final side = (dec.shape as StadiumBorder).side;
            expect(side, equals(BorderSide.none));
          }
        }
      }
    }

    // reduceTransparency = true (without highContrast) & highContrast = true
    for (final mode in const [
      (rt: true, hc: false),
      (rt: false, hc: true),
    ]) {
      for (final brightness in Brightness.values) {
        final expectedTokens = GrassBagTokens.resolve(
          GrassBagAccent.teal,
          brightness,
          highContrast: mode.hc,
        );
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = ctrl.state.copyWith(glassTier: GrassBagGlassTier.liquid);
        await tester.pumpWidget(
          _wrapHarness(
            brightness: brightness,
            tier: GrassBagGlassTier.liquid,
            reduceTransparency: mode.rt,
            highContrast: mode.hc,
            container: container,
            home: const MiniAppsCenterPage(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(tester.takeException(), isNull);

        // All cards fall back to opaque t.cardSolid with crisp t.sepStrong outline.
        for (final card in tester.widgetList<GrassBagNeutralGlassCard>(
          find.byType(GrassBagNeutralGlassCard),
        )) {
          expect(card.borderColor, equals(expectedTokens.sepStrong));
          expect(card.borderWidth, equals(1.0));
        }

        // Studio divider upgrades to t.sepStrong.
        final studioDivider = tester.widget<Divider>(find.byType(Divider).first);
        expect(studioDivider.color, equals(expectedTokens.sepStrong));
        if (mode.hc) {
          expect(studioDivider.thickness, equals(1.0));
        }

        // Every StadiumBorder capsule gets opaque fill + crisp accessible border.
        for (final el in find.byType(Container).evaluate()) {
          final dec = (el.widget as Container).decoration;
          if (dec is ShapeDecoration && dec.shape is StadiumBorder) {
            expect(dec.color, isNotNull);
            expect(dec.color!.a, closeTo(1.0, 0.001));
            final side = (dec.shape as StadiumBorder).side;
            expect(side.width, equals(0.9));
            if (mode.rt && !mode.hc) {
              expect(side.color, equals(expectedTokens.sepStrong));
            }
          }
        }
      }
    }
  });

  testWidgets('MiniAppAiBuilderSheetContent 三档材质与 reduceTransparency/高对比度回归',
      (tester) async {
    if (isBeforeCapture) return;
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    // Normal mode across all 3 tiers: pure neutral divider, borderless unselected chips/dot.
    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in Brightness.values) {
        await tester.pumpWidget(
          _wrapHarness(
            brightness: brightness,
            tier: tier,
            home: _BuilderSheetLauncher(tier: tier),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 360));
        expect(tester.takeException(), isNull);

        final divider = tester.widget<Divider>(find.byType(Divider).first);
        expect(divider.color, isNotNull);
        expect(_isPureNeutral(divider.color!), isTrue);

        final ideaChip = tester.widget<Container>(
          find
              .descendant(
                of: find.byKey(const ValueKey('ai-builder-idea-habit')),
                matching: find.byType(Container),
              )
              .first,
        );
        final ideaDec = ideaChip.decoration as ShapeDecoration;
        expect(_isPureNeutral(ideaDec.color!), isTrue);
        expect((ideaDec.shape as StadiumBorder).side, equals(BorderSide.none));

        final swatchToggle = tester.widget<Container>(
          find
              .descendant(
                of: find.byKey(const ValueKey('ai-builder-swatch-toggle')),
                matching: find.byType(Container),
              )
              .first,
        );
        final toggleDec = swatchToggle.decoration as ShapeDecoration;
        expect((toggleDec.shape as StadiumBorder).side, equals(BorderSide.none));

        Navigator.of(tester.element(find.byType(_BuilderSheetLauncher))).pop();
        await tester.pumpAndSettle();
      }
    }

    // Accessibility fallback: reduceTransparency & highContrast both enforce solid fills + t.sepStrong.
    for (final mode in const [
      (rt: true, hc: false),
      (rt: false, hc: true),
    ]) {
      final expectedTokens = GrassBagTokens.resolve(
        GrassBagAccent.teal,
        Brightness.dark,
        highContrast: mode.hc,
      );
      await tester.pumpWidget(
        _wrapHarness(
          brightness: Brightness.dark,
          tier: GrassBagGlassTier.liquid,
          reduceTransparency: mode.rt,
          highContrast: mode.hc,
          home: const _BuilderSheetLauncher(tier: GrassBagGlassTier.liquid),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));
      expect(tester.takeException(), isNull);

      final divider = tester.widget<Divider>(find.byType(Divider).first);
      expect(divider.color, equals(expectedTokens.sepStrong));

      final ideaChip = tester.widget<Container>(
        find
            .descendant(
              of: find.byKey(const ValueKey('ai-builder-idea-habit')),
              matching: find.byType(Container),
            )
            .first,
      );
      final ideaDec = ideaChip.decoration as ShapeDecoration;
      expect(ideaDec.color!.a, closeTo(1.0, 0.001));
      expect((ideaDec.shape as StadiumBorder).side.color,
          equals(expectedTokens.sepStrong));
      expect((ideaDec.shape as StadiumBorder).side.width, equals(0.9));

      final swatchToggle = tester.widget<Container>(
        find
            .descendant(
              of: find.byKey(const ValueKey('ai-builder-swatch-toggle')),
              matching: find.byType(Container),
            )
            .first,
      );
      final toggleDec = swatchToggle.decoration as ShapeDecoration;
      expect(toggleDec.color!.a, closeTo(1.0, 0.001));
      expect((toggleDec.shape as StadiumBorder).side.width, equals(0.9));

      final copyContainer = tester.widget<Container>(
        find
            .descendant(
              of: find.byKey(const ValueKey('ai-builder-copy')),
              matching: find.byType(Container),
            )
            .first,
      );
      final copyDec = copyContainer.decoration as ShapeDecoration;
      expect(copyDec.color!.a, closeTo(1.0, 0.001));
      final copySide = (copyDec.shape as CircleBorder).side;
      expect(copySide.color, equals(expectedTokens.sepStrong));
      expect(copySide.width, equals(1.0));

      final unselectedPreset = tester.widget<Container>(
        find
            .descendant(
              of: find.byKey(const ValueKey('ai-builder-preset-minimalFlat')),
              matching: find.byType(Container),
            )
            .first,
      );
      final unselectedDec = unselectedPreset.decoration as ShapeDecoration;
      expect(unselectedDec.color!.a, closeTo(1.0, 0.001));
      final unselectedSide =
          (unselectedDec.shape as RoundedSuperellipseBorder).side;
      expect(unselectedSide.color, equals(expectedTokens.sepStrong));
      expect(unselectedSide.width, equals(0.9));

      // Verify swatch auto dot inner circle border when unselected.
      await tester.tap(find.byKey(const ValueKey('ai-builder-swatch-emerald')));
      await tester.pump();
      final autoDotInner = tester.widget<Container>(
        find
            .descendant(
              of: find.byKey(const ValueKey('ai-builder-swatch-auto')),
              matching: find.byType(Container),
            )
            .at(1),
      );
      final autoDec = autoDotInner.decoration as BoxDecoration;
      expect(autoDec.color!.a, closeTo(1.0, 0.001));
      expect(autoDec.border, isNotNull);
      expect((autoDec.border as Border).top.color,
          equals(expectedTokens.sepStrong));
      expect((autoDec.border as Border).top.width, equals(1.0));

      Navigator.of(tester.element(find.byType(_BuilderSheetLauncher))).pop();
      await tester.pumpAndSettle();
    }
  });

  test('源码守卫：清理全部 0E1E32 并接入 GlassAccessibilityData.reduceTransparency', () {
    if (isBeforeCapture) return;
    final src = File('lib/ui/features/mini_apps_page.dart').readAsStringSync();

    expect(src.toUpperCase(), isNot(contains('0E1E32')));
    expect(src, contains('GlassAccessibilityData.of(context).reduceTransparency'));
    expect(src, contains('resolveAmbientGlassTier'));
    expect(src, isNot(contains('BoxShadow(')));
    expect(src, isNot(contains('width: 0.5')));
    expect(RegExp(r'\bOpacity\s*\(').hasMatch(src), isFalse);
  });
}
