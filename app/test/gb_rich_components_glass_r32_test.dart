import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/gb_rich_components.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/scripting_navigation_shell.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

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
          loader.addFont(
            Future<ByteData>.value(ByteData.sublistView(await f.readAsBytes())),
          );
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

  const sansWithCjk = [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ];
  await tryLoad('SFPro', sansWithCjk);
  await tryLoad('.SF Pro Text', sansWithCjk);
  await tryLoad('.SF UI Text', sansWithCjk);
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Menlo.ttc',
  ]);
  final home = Platform.environment['HOME'] ?? '';
  final pubCache = Directory('$home/.pub-cache/hosted/pub.dev');
  final cupertinoPaths = <String>[];
  if (pubCache.existsSync()) {
    for (final e in pubCache.listSync()) {
      if (e is Directory && e.path.contains('cupertino_icons-')) {
        cupertinoPaths.add('${e.path}/assets/CupertinoIcons.ttf');
      }
    }
  }
  await tryLoad('packages/cupertino_icons/CupertinoIcons', cupertinoPaths);
}

List<GbChartDatum> _multiSeriesData() => const [
      GbChartDatum(label: '周一', value: 42, series: '营收', color: Color(0xFF007AFF)),
      GbChartDatum(label: '周二', value: 58, series: '营收', color: Color(0xFF007AFF)),
      GbChartDatum(label: '周三', value: 53, series: '营收', color: Color(0xFF007AFF)),
      GbChartDatum(label: '周四', value: 84, series: '营收', color: Color(0xFF007AFF)),
      GbChartDatum(label: '周五', value: 76, series: '营收', color: Color(0xFF007AFF)),
      GbChartDatum(label: '周六', value: 94, series: '营收', color: Color(0xFF007AFF)),
      GbChartDatum(label: '周日', value: 88, series: '营收', color: Color(0xFF007AFF)),
      GbChartDatum(label: '周一', value: 28, series: '流量', color: Color(0xFF34C759)),
      GbChartDatum(label: '周二', value: 39, series: '流量', color: Color(0xFF34C759)),
      GbChartDatum(label: '周三', value: 48, series: '流量', color: Color(0xFF34C759)),
      GbChartDatum(label: '周四', value: 62, series: '流量', color: Color(0xFF34C759)),
      GbChartDatum(label: '周五', value: 71, series: '流量', color: Color(0xFF34C759)),
      GbChartDatum(label: '周六', value: 68, series: '流量', color: Color(0xFF34C759)),
      GbChartDatum(label: '周日', value: 81, series: '流量', color: Color(0xFF34C759)),
    ];

List<GbChartDatum> _barData() => const [
      GbChartDatum(label: '1月', value: 64, color: Color(0xFF007AFF)),
      GbChartDatum(label: '2月', value: 92, color: Color(0xFF32ADE6)),
      GbChartDatum(label: '3月', value: 85, color: Color(0xFF34C759)),
      GbChartDatum(label: '4月', value: 98, color: Color(0xFF5856D6)),
      GbChartDatum(label: '5月', value: 74, color: Color(0xFFFF9500)),
      GbChartDatum(label: '6月', value: 89, color: Color(0xFFFF2D55)),
    ];

Widget _buildHost({
  required Brightness brightness,
  required Widget child,
  GlobalKey? boundaryKey,
  GrassBagGlassTier tier = GrassBagGlassTier.liquid,
  MiniAppSurfaceStyle surfaceStyle = MiniAppSurfaceStyle.liquidGlass,
  bool highContrast = false,
  bool reduceTransparency = false,
}) {
  final isDark = brightness == Brightness.dark;
  final baseTokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = baseTokens.toMaterialTheme();
  final theme = baseTheme.copyWith(
    textTheme: baseTheme.textTheme.apply(
      fontFamily: 'SFPro',
      fontFamilyFallback: const ['HiraginoSansGB'],
    ),
  );
  final miniTheme = MiniAppThemeResolver.resolve(
    config: MiniAppThemeConfig(
      preset: MiniAppThemePreset.liquidGlass,
      surfaceStyle: surfaceStyle,
    ),
    hostBrightness: brightness,
    hostTokens: baseTokens,
    hostGlassTier: tier,
    highContrast: highContrast,
    reduceTransparency: reduceTransparency,
  );

  final app = ProviderScope(
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (context, inner) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          disableAnimations: true,
          highContrast: highContrast,
        ),
        child: GrassBagGlassTierScope(
          tier: tier,
          child: GlassAccessibilityScope(
            reduceTransparency: reduceTransparency,
            child: MiniAppThemeScope(
              theme: miniTheme,
              child: inner ?? const SizedBox.shrink(),
            ),
          ),
        ),
      ),
      home: Scaffold(
        backgroundColor:
            isDark ? const Color(0xFF0A0D14) : const Color(0xFFEEF3FA),
        body: GrassBagGlassPage(
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: isDark
                    ? const [
                        Color(0xFF0D1426),
                        Color(0xFF15192B),
                        Color(0xFF0E1D27),
                      ]
                    : const [
                        Color(0xFFEAF2FF),
                        Color(0xFFF6F1FB),
                        Color(0xFFE8F7F4),
                      ],
              ),
            ),
            child: child,
          ),
        ),
      ),
    ),
  );

  return boundaryKey != null
      ? RepaintBoundary(key: boundaryKey, child: app)
      : app;
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey key,
  String outPath,
) async {
  await tester.runAsync(() async {
    final boundary =
        key.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) {
      throw StateError('Missing RenderRepaintBoundary for $outPath');
    }
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final file = File(outPath);
    file.parent.createSync(recursive: true);
    await file.writeAsBytes(data.buffer.asUint8List(), flush: true);
  });
}

void main() {
  final outDir = Platform.environment['GB_R32_CAPTURE_DIR']?.trim() ?? '';

  setUpAll(() async {
    await _loadRealFontsIfAvailable();
  });

  group('GbMiniChartView crosshair tooltip glass tiers & a11y', () {
    for (final spec in [
      (
        name: 'liquid',
        tier: GrassBagGlassTier.liquid,
        surfaceStyle: MiniAppSurfaceStyle.liquidGlass,
        highContrast: false,
        reduceTransparency: false,
        expectGlass: true,
      ),
      (
        name: 'frosted',
        tier: GrassBagGlassTier.frosted,
        surfaceStyle: MiniAppSurfaceStyle.frosted,
        highContrast: false,
        reduceTransparency: false,
        expectGlass: true,
      ),
      (
        name: 'solid',
        tier: GrassBagGlassTier.solid,
        surfaceStyle: MiniAppSurfaceStyle.solid,
        highContrast: false,
        reduceTransparency: false,
        expectGlass: false,
      ),
      (
        name: 'highContrast',
        tier: GrassBagGlassTier.liquid,
        surfaceStyle: MiniAppSurfaceStyle.liquidGlass,
        highContrast: true,
        reduceTransparency: false,
        expectGlass: false,
      ),
      (
        name: 'reduceTransparency',
        tier: GrassBagGlassTier.liquid,
        surfaceStyle: MiniAppSurfaceStyle.liquidGlass,
        highContrast: false,
        reduceTransparency: true,
        expectGlass: false,
      ),
    ]) {
      testWidgets('area tooltip adapts to ${spec.name} mode', (tester) async {
        await tester.pumpWidget(
          _buildHost(
            brightness: Brightness.dark,
            tier: spec.tier,
            surfaceStyle: spec.surfaceStyle,
            highContrast: spec.highContrast,
            reduceTransparency: spec.reduceTransparency,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: GbMiniChartView(
                  title: '趋势',
                  kind: 'area',
                  height: 185,
                  data: _multiSeriesData(),
                  chartYAxis: const GbChartAxisConfig(visible: true),
                  chartXAxis: const GbChartAxisConfig(visible: true),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final surface = find.byKey(const ValueKey('gb-chart-interactive-surface'));
        final rect = tester.getRect(surface);
        await tester.tapAt(Offset(rect.left + rect.width * 0.48, rect.center.dy));
        await tester.pumpAndSettle();

        final tooltipFinder = find.byKey(const ValueKey('gb-chart-crosshair-tooltip'));
        expect(tooltipFinder, findsOneWidget);

        final glassSurface = tester.widget<ScriptingIos27GlassSurface>(tooltipFinder);
        expect(glassSurface.tier, spec.expectGlass ? spec.tier : GrassBagGlassTier.solid);
        expect(glassSurface.clearGlass, isTrue);
        expect(glassSurface.elevatedShadow, isFalse);

        final hwGlassFinder = find.descendant(
          of: tooltipFinder,
          matching: find.byType(GrassBagGlass),
        );
        if (spec.expectGlass) {
          expect(hwGlassFinder, findsOneWidget);
          final hwGlass = tester.widget<GrassBagGlass>(hwGlassFinder);
          expect(hwGlass.tier, spec.tier);
          expect(hwGlass.elevated, isFalse);
          expect(hwGlass.clearGlass, isTrue);
        } else {
          expect(hwGlassFinder, findsNothing);
          final decorated = tester.widget<DecoratedBox>(
            find.descendant(
              of: tooltipFinder,
              matching: find.byType(DecoratedBox),
            ).first,
          );
          final shapeDeco = decorated.decoration as ShapeDecoration;
          expect(shapeDeco.shadows, isNull);
          if (spec.highContrast) {
            final side = (shapeDeco.shape as RoundedSuperellipseBorder).side;
            expect(side.width, greaterThanOrEqualTo(1.0));
          }
        }
      });
    }

    testWidgets('bar tooltip uses ScriptingIos27GlassSurface when scrubbed', (tester) async {
      await tester.pumpWidget(
        _buildHost(
          brightness: Brightness.light,
          tier: GrassBagGlassTier.liquid,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: GbMiniChartView(
                title: '达成率',
                kind: 'bar',
                height: 170,
                data: _barData(),
                ruleValue: 82,
                ruleLabel: '目标 82%',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final surface = find.byKey(const ValueKey('gb-chart-interactive-surface'));
      final rect = tester.getRect(surface);
      final drag = await tester.startGesture(
        Offset(rect.left + rect.width * 0.42, rect.center.dy),
      );
      await tester.pump();
      await drag.moveBy(const Offset(24, 0));
      await tester.pump();

      final tooltipFinder = find.byKey(const ValueKey('gb-chart-crosshair-tooltip'));
      expect(tooltipFinder, findsOneWidget);
      expect(tester.widget<ScriptingIos27GlassSurface>(tooltipFinder).tier, GrassBagGlassTier.liquid);
      expect(
        find.descendant(of: tooltipFinder, matching: find.byType(GrassBagGlass)),
        findsOneWidget,
      );

      await drag.up();
      await tester.pumpAndSettle();
    });
  });

  group('GbMiniChartView rule badge borderless standard vs highContrast', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      testWidgets('standard ${brightness.name} uses soft fill without border', (tester) async {
        await tester.pumpWidget(
          _buildHost(
            brightness: brightness,
            highContrast: false,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: GbMiniChartView(
                  kind: 'bar',
                  height: 170,
                  data: _barData(),
                  ruleValue: 82,
                  ruleLabel: '目标 82%',
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final badge = tester.widget<Container>(
          find.byKey(const ValueKey('gb-chart-rule-label-badge')),
        );
        final deco = badge.decoration! as BoxDecoration;
        expect(deco.border, isNull);
        expect(deco.color, isNotNull);
      });

      testWidgets('highContrast ${brightness.name} enables crisp border', (tester) async {
        await tester.pumpWidget(
          _buildHost(
            brightness: brightness,
            highContrast: true,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: GbMiniChartView(
                  kind: 'bar',
                  height: 170,
                  data: _barData(),
                  ruleValue: 82,
                  ruleLabel: '目标 82%',
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final badge = tester.widget<Container>(
          find.byKey(const ValueKey('gb-chart-rule-label-badge')),
        );
        final deco = badge.decoration! as BoxDecoration;
        expect(deco.border, isNotNull);
        expect((deco.border! as Border).top.width, 1.0);
      });
    }
  });

  group('GbColorPickerControl swatch & preview borders', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      testWidgets('standard ${brightness.name} removes default borders except selected ring', (tester) async {
        await tester.pumpWidget(
          _buildHost(
            brightness: brightness,
            highContrast: false,
            child: Center(
              child: GbColorPickerControl(
                title: '主题强调色',
                hexColor: '#007AFF',
                onChanged: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('主题强调色'));
        await tester.pumpAndSettle();

        final selected = tester.widget<Container>(
          find.byKey(const ValueKey('gb-color-picker-swatch-#007AFF')),
        );
        final selectedDeco = selected.decoration! as BoxDecoration;
        expect(selectedDeco.border, isNotNull);
        expect((selectedDeco.border! as Border).top.width, 2.5);

        final unselected = tester.widget<Container>(
          find.byKey(const ValueKey('gb-color-picker-swatch-#34C759')),
        );
        final unselectedDeco = unselected.decoration! as BoxDecoration;
        expect(unselectedDeco.border, isNull);

        final preview = tester.widget<Container>(
          find.byKey(const ValueKey('gb-color-picker-preview')),
        );
        final previewDeco = preview.decoration! as BoxDecoration;
        expect(previewDeco.border, isNull);
      });

      testWidgets('highContrast ${brightness.name} adds crisp borders to unselected swatches & preview', (tester) async {
        await tester.pumpWidget(
          _buildHost(
            brightness: brightness,
            highContrast: true,
            child: Center(
              child: GbColorPickerControl(
                title: '主题强调色',
                hexColor: '#007AFF',
                onChanged: (_) {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('主题强调色'));
        await tester.pumpAndSettle();

        final unselected = tester.widget<Container>(
          find.byKey(const ValueKey('gb-color-picker-swatch-#34C759')),
        );
        final unselectedDeco = unselected.decoration! as BoxDecoration;
        expect(unselectedDeco.border, isNotNull);
        expect((unselectedDeco.border! as Border).top.width, 1.0);

        final preview = tester.widget<Container>(
          find.byKey(const ValueKey('gb-color-picker-preview')),
        );
        final previewDeco = preview.decoration! as BoxDecoration;
        expect(previewDeco.border, isNotNull);
        expect((previewDeco.border! as Border).top.width, 1.0);
      });
    }
  });

  group('GbAvatarBadge borderless standard vs highContrast', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      testWidgets('standard ${brightness.name} has no outer border', (tester) async {
        await tester.pumpWidget(
          _buildHost(
            brightness: brightness,
            highContrast: false,
            child: const Center(
              child: GbAvatarBadge(label: 'CK', color: Color(0xFF34C759), size: 46, online: true),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final circle = tester.widget<Container>(
          find.byKey(const ValueKey('gb-avatar-badge-circle')),
        );
        expect((circle.decoration! as BoxDecoration).border, isNull);
      });

      testWidgets('highContrast ${brightness.name} enables crisp border', (tester) async {
        await tester.pumpWidget(
          _buildHost(
            brightness: brightness,
            highContrast: true,
            child: const Center(
              child: GbAvatarBadge(label: 'CK', color: Color(0xFF34C759), size: 46, online: true),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final circle = tester.widget<Container>(
          find.byKey(const ValueKey('gb-avatar-badge-circle')),
        );
        final border = (circle.decoration! as BoxDecoration).border! as Border;
        expect(border.top.width, 1.0);
      });
    }
  });

  if (outDir.isNotEmpty) {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final tag = brightness == Brightness.dark ? 'dark' : 'light';
      testWidgets('capture $tag charts & avatars', (tester) async {
        tester.view.physicalSize = const Size(430, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final key = GlobalKey();
        final isDark = brightness == Brightness.dark;

        await tester.pumpWidget(
          _buildHost(
            brightness: brightness,
            boundaryKey: key,
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      isDark ? '深色模式 · 组件对比' : '浅色模式 · 组件对比',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                        color: isDark ? Colors.white : const Color(0xFF141821),
                        fontFamily: 'SFPro',
                        fontFamilyFallback: const ['HiraginoSansGB'],
                      ),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      key: const ValueKey('capture-area-chart'),
                      child: GbMiniChartView(
                        title: '营收与活跃趋势（双曲线穿底）',
                        kind: 'area',
                        height: 185,
                        data: _multiSeriesData(),
                        chartLegend: GbChartLegendPosition.top,
                        chartYAxis: const GbChartAxisConfig(visible: true, tickCount: 4),
                        chartXAxis: const GbChartAxisConfig(visible: true),
                      ),
                    ),
                    const SizedBox(height: 14),
                    SizedBox(
                      key: const ValueKey('capture-bar-chart'),
                      child: GbMiniChartView(
                        title: '月度达成率（规则线标签 + 十字浮标）',
                        kind: 'bar',
                        height: 168,
                        data: _barData(),
                        ruleValue: 82,
                        ruleLabel: '目标 82%',
                        chartYAxis: const GbChartAxisConfig(visible: true, tickCount: 4),
                        chartXAxis: const GbChartAxisConfig(visible: true),
                      ),
                    ),
                    const SizedBox(height: 14),
                    GrassBagNeutralGlassCard(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'GbAvatarBadge（标准态）',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: isDark
                                    ? Colors.white.withValues(alpha: 0.72)
                                    : Colors.black.withValues(alpha: 0.62),
                                fontFamily: 'SFPro',
                                fontFamilyFallback: const ['HiraginoSansGB'],
                              ),
                            ),
                            const SizedBox(height: 10),
                            const Row(
                              mainAxisAlignment: MainAxisAlignment.spaceAround,
                              children: [
                                GbAvatarBadge(label: '林', color: Color(0xFF007AFF), size: 46, online: true),
                                GbAvatarBadge(label: 'CK', color: Color(0xFF34C759), size: 46),
                                GbAvatarBadge(label: 'MQ', color: Color(0xFFAF52DE), size: 46, online: true),
                                GbAvatarBadge(label: '苏', color: Color(0xFFFF9500), size: 46),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    GbColorPickerControl(
                      title: '主题强调色',
                      hexColor: '#007AFF',
                      onChanged: (_) {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final areaSurface = find.descendant(
          of: find.byKey(const ValueKey('capture-area-chart')),
          matching: find.byKey(const ValueKey('gb-chart-interactive-surface')),
        );
        final areaRect = tester.getRect(areaSurface);
        await tester.tapAt(Offset(areaRect.left + areaRect.width * 0.48, areaRect.center.dy));
        await tester.pumpAndSettle();

        final barSurface = find.descendant(
          of: find.byKey(const ValueKey('capture-bar-chart')),
          matching: find.byKey(const ValueKey('gb-chart-interactive-surface')),
        );
        final barRect = tester.getRect(barSurface);
        final drag = await tester.startGesture(
          Offset(barRect.left + barRect.width * 0.42, barRect.center.dy),
        );
        await tester.pump();
        await drag.moveBy(const Offset(24, 0));
        await tester.pump();
        await drag.moveBy(const Offset(4, 0));
        await tester.pump(const Duration(milliseconds: 300));

        await _capture(tester, key, '$outDir/charts_avatars_$tag.png');
        await drag.up();
        await tester.pumpAndSettle();
      });

      testWidgets('capture $tag color picker sheet', (tester) async {
        tester.view.physicalSize = const Size(430, 420);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final key = GlobalKey();
        await tester.pumpWidget(
          _buildHost(
            brightness: brightness,
            boundaryKey: key,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: GbColorPickerControl(
                  title: '主题强调色',
                  hexColor: '#007AFF',
                  onChanged: (_) {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('主题强调色'));
        await tester.pumpAndSettle();

        await _capture(tester, key, '$outDir/color_picker_$tag.png');
      });
    }
  }
}
