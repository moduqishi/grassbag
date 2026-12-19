import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/scripting_navigation_shell.dart';
import 'package:grassbag/ui_adapter/scripting_runtime.dart';
import 'package:grassbag/ui_adapter/scripting_widget_renderer.dart';

ScriptingEngine _createTestEngine() => ScriptingEngine(
      files: const {'index.tsx': 'export default function App() { return null; }'},
      entryFile: 'index.tsx',
      hostBindingsBuilder: (_) => const <String, Object?>{},
      packageId: 'r33-b1-renderer-glass-test',
    );

Widget _wrapHost({
  required Widget child,
  Brightness brightness = Brightness.light,
  GrassBagGlassTier scopeTier = GrassBagGlassTier.liquid,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool mqHighContrast = false,
  Size viewport = const Size(430, 820),
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final themeData = tokens.toMaterialTheme();
  final miniTheme = MiniAppThemeResolver.resolve(
    hostBrightness: brightness,
    hostTokens: tokens,
    hostGlassTier: scopeTier,
    highContrast: highContrast,
    reduceTransparency: reduceTransparency,
    solidTier: scopeTier == GrassBagGlassTier.solid,
  );

  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: themeData,
    home: MediaQuery(
      data: MediaQueryData(
        size: viewport,
        devicePixelRatio: 2.0,
        highContrast: mqHighContrast,
      ),
      child: GrassBagGlassTierScope(
        tier: scopeTier,
        child: MiniAppThemeScope(
          theme: miniTheme,
          child: Scaffold(
            backgroundColor: brightness == Brightness.dark
                ? const Color(0xFF0C0D10)
                : const Color(0xFFF2F2F7),
            body: Center(child: child),
          ),
        ),
      ),
    ),
  );
}

Future<void> _loadPreviewFontsIfPresent() async {
  final cupertinoCandidates = [
    'build/unit_test_assets/packages/cupertino_icons/assets/CupertinoIcons.ttf',
    '${Platform.environment['HOME']}/.pub-cache/hosted/pub.dev/cupertino_icons-1.0.9/assets/CupertinoIcons.ttf',
  ];
  for (final p in cupertinoCandidates) {
    final f = File(p);
    if (f.existsSync()) {
      final loader = FontLoader('packages/cupertino_icons/CupertinoIcons');
      loader.addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())));
      await loader.load();
      break;
    }
  }
  const cjkCandidates = [
    '/System/Library/Fonts/STHeiti Medium.ttc',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ];
  for (final p in cjkCandidates) {
    final f = File(p);
    if (f.existsSync()) {
      final bytes = f.readAsBytesSync();
      for (final fam in [
        'SF Pro Display',
        'SF Pro Text',
        '.AppleSystemUIFont',
        'Roboto',
        'sans-serif',
        'FlutterTest',
        'Ahem',
      ]) {
        final loader = FontLoader(fam);
        loader.addFont(Future.value(ByteData.sublistView(bytes)));
        await loader.load();
      }
      break;
    }
  }
}

/// Active media-style backdrop content placed beneath floating Liquid Glass
/// surfaces so real optical translucency and refraction are clearly visible.
class _ActiveBackdropPainter extends CustomPainter {
  const _ActiveBackdropPainter({required this.isDark});
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..color = isDark ? const Color(0xFF14171D) : const Color(0xFFE6EBF2),
    );
    final blobs = isDark
        ? [
            (const Offset(0.18, 0.28), 0.46, const Color(0xFF0A84FF)),
            (const Offset(0.76, 0.34), 0.44, const Color(0xFF30D158)),
            (const Offset(0.52, 0.78), 0.48, const Color(0xFFFF9F0A)),
          ]
        : [
            (const Offset(0.18, 0.26), 0.48, const Color(0xFF5AC8FA)),
            (const Offset(0.78, 0.32), 0.46, const Color(0xFF34C759)),
            (const Offset(0.50, 0.78), 0.50, const Color(0xFFFF9500)),
          ];
    for (final b in blobs) {
      final center = Offset(size.width * b.$1.dx, size.height * b.$1.dy);
      final radius = math.max(size.width, size.height) * b.$2;
      canvas.drawCircle(
        center,
        radius,
        Paint()
          ..shader = RadialGradient(
            colors: [
              b.$3.withValues(alpha: isDark ? 0.62 : 0.72),
              b.$3.withValues(alpha: 0.0),
            ],
          ).createShader(Rect.fromCircle(center: center, radius: radius)),
      );
    }
    final barPaint = Paint()
      ..color = (isDark ? Colors.white : Colors.black)
          .withValues(alpha: isDark ? 0.14 : 0.10)
      ..strokeWidth = 2.0;
    for (double x = 14; x < size.width; x += 26) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), barPaint);
    }
    const dotColors = [
      Color(0xFFFF375F),
      Color(0xFF0A84FF),
      Color(0xFFFFD60A),
      Color(0xFF30D158),
      Color(0xFFBF5AF2),
    ];
    for (var i = 0; i < 6; i++) {
      final cx = size.width * (0.12 + i * 0.155);
      final cy = size.height * (i.isEven ? 0.42 : 0.60);
      canvas.drawCircle(
        Offset(cx, cy),
        14,
        Paint()..color = dotColors[i % dotColors.length].withValues(alpha: 0.75),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _ActiveBackdropPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

ScriptingVNode _buildLiveActivityNode() => const ScriptingVNode(
      tag: 'LiveActivityUI',
      props: {
        'compactLeading': ScriptingVNode(
          tag: 'HStack',
          props: {'spacing': 6},
          children: [
            ScriptingVNode(
              tag: 'Image',
              props: {'systemName': 'waveform', 'fontSize': 14},
            ),
            ScriptingVNode(
              tag: 'Text',
              props: {'fontSize': 13, 'fontWeight': 'semibold'},
              children: ['正在播放'],
            ),
          ],
        ),
        'compactTrailing': ScriptingVNode(
          tag: 'Text',
          props: {'fontSize': 12.5, 'fontWeight': 'semibold'},
          children: ['02:18'],
        ),
      },
    );

ScriptingVNode _buildControlGroupNode() => const ScriptingVNode(
      tag: 'ControlGroup',
      props: {'spacing': 6},
      children: [
        ScriptingVNode(
          tag: 'HStack',
          props: {'spacing': 6, 'padding': {'horizontal': 10, 'vertical': 6}},
          children: [
            ScriptingVNode(
              tag: 'Image',
              props: {'systemName': 'backward.fill', 'fontSize': 13},
            ),
            ScriptingVNode(
              tag: 'Text',
              props: {'fontSize': 12.5, 'fontWeight': 'semibold'},
              children: ['上一曲'],
            ),
          ],
        ),
        ScriptingVNode(
          tag: 'HStack',
          props: {'spacing': 6, 'padding': {'horizontal': 10, 'vertical': 6}},
          children: [
            ScriptingVNode(
              tag: 'Image',
              props: {'systemName': 'play.fill', 'fontSize': 13},
            ),
            ScriptingVNode(
              tag: 'Text',
              props: {'fontSize': 12.5, 'fontWeight': 'semibold'},
              children: ['播放'],
            ),
          ],
        ),
        ScriptingVNode(
          tag: 'HStack',
          props: {'spacing': 6, 'padding': {'horizontal': 10, 'vertical': 6}},
          children: [
            ScriptingVNode(
              tag: 'Image',
              props: {'systemName': 'forward.fill', 'fontSize': 13},
            ),
            ScriptingVNode(
              tag: 'Text',
              props: {'fontSize': 12.5, 'fontWeight': 'semibold'},
              children: ['下一曲'],
            ),
          ],
        ),
      ],
    );

ScriptingVNode _buildMapNode() => const ScriptingVNode(
      tag: 'Map',
      props: {'height': 156},
      children: [
        ScriptingVNode(
          tag: 'Marker',
          props: {'title': '外滩', 'systemImage': 'location.fill'},
        ),
        ScriptingVNode(
          tag: 'Marker',
          props: {'title': '人民广场', 'systemImage': 'building.2.fill'},
        ),
        ScriptingVNode(
          tag: 'Marker',
          props: {'title': '陆家嘴', 'systemImage': 'sparkles'},
        ),
      ],
    );

ScriptingVNode _buildToastHostNode({
  String? backgroundColor,
  String? textColor,
  double? cornerRadius,
}) =>
    ScriptingVNode(
      tag: 'ZStack',
      props: {
        'toast': {
          'isPresented': true,
          'message': '已同步到云端 · 3 项更新',
          'position': 'bottom',
          if (backgroundColor != null) 'backgroundColor': backgroundColor,
          if (textColor != null) 'textColor': textColor,
          if (cornerRadius != null) 'cornerRadius': cornerRadius,
        },
      },
      children: const [
        ScriptingVNode(
          tag: 'VStack',
          props: {
            'frame': {'height': 120},
          },
          children: [],
        ),
      ],
    );

ScriptingVNode _buildShadowCardNode({bool isDark = false}) => ScriptingVNode(
      tag: 'HStack',
      props: {'spacing': 12},
      children: [
        ScriptingVNode(
          tag: 'VStack',
          props: {
            'padding': {'horizontal': 14, 'vertical': 12},
            'background': isDark ? '#1C1D22' : '#FFFFFF',
            'cornerRadius': 14,
            'shadow': true,
          },
          children: const [
            ScriptingVNode(
              tag: 'Text',
              props: {'fontSize': 12.5, 'fontWeight': 'semibold'},
              children: ['默认 shadow: true'],
            ),
          ],
        ),
        ScriptingVNode(
          tag: 'VStack',
          props: {
            'padding': {'horizontal': 14, 'vertical': 12},
            'background': isDark ? '#1C1D22' : '#FFFFFF',
            'cornerRadius': 14,
            'shadow': {'radius': 14, 'y': 6},
          },
          children: const [
            ScriptingVNode(
              tag: 'Text',
              props: {'fontSize': 12.5, 'fontWeight': 'semibold'},
              children: ['shadow Map r:14'],
            ),
          ],
        ),
      ],
    );

Widget _buildShowcaseCard({
  required String title,
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required ScriptingEngine engine,
}) {
  final isDark = brightness == Brightness.dark;
  final labelColor = isDark ? const Color(0xFFEBEBF5) : const Color(0xFF1C1C1E);
  final subColor = isDark ? const Color(0xFF98989F) : const Color(0xFF6E6E73);
  final bg = isDark ? const Color(0xFF0C0D10) : const Color(0xFFF2F2F7);

  Widget activeBackdropBox({required double height, required Widget child}) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(18),
      child: SizedBox(
        height: height,
        child: Stack(
          fit: StackFit.expand,
          children: [
            CustomPaint(painter: _ActiveBackdropPainter(isDark: isDark)),
            child,
          ],
        ),
      ),
    );
  }

  return Container(
    width: 410,
    padding: const EdgeInsets.all(16),
    color: bg,
    child: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          title,
          style: TextStyle(
            fontFamily: 'SF Pro Text',
            fontSize: 13.5,
            fontWeight: FontWeight.w700,
            color: labelColor,
          ),
        ),
        const SizedBox(height: 12),
        Text(
          '1. LiveActivityUI 灵动岛预览胶囊（活跃背景穿底）',
          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: subColor),
        ),
        const SizedBox(height: 6),
        activeBackdropBox(
          height: 78,
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 18),
              child: ScriptingVNodeRenderer(
                node: _buildLiveActivityNode(),
                engine: engine,
                tier: tier,
              ),
            ),
          ),
        ),
        const SizedBox(height: 12),
        Text(
          '2. 悬浮 Toast 胶囊（活跃背景穿底）',
          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: subColor),
        ),
        const SizedBox(height: 6),
        activeBackdropBox(
          height: 92,
          child: ScriptingVNodeRenderer(
            node: _buildToastHostNode(),
            engine: engine,
            tier: tier,
          ),
        ),
        const SizedBox(height: 12),
        Text(
          '3. ControlGroup 控件组（活跃背景穿底）',
          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: subColor),
        ),
        const SizedBox(height: 6),
        activeBackdropBox(
          height: 68,
          child: Center(
            child: ScriptingVNodeRenderer(
              node: _buildControlGroupNode(),
              engine: engine,
              tier: tier,
            ),
          ),
        ),
        const SizedBox(height: 12),
        Text(
          '4. Legacy 降级 Map 视图 & MapKit 浮标',
          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: subColor),
        ),
        const SizedBox(height: 6),
        ScriptingVNodeRenderer(
          node: _buildMapNode(),
          engine: engine,
          tier: tier,
        ),
        const SizedBox(height: 12),
        Text(
          '5. 通用 shadow 修饰符（中性画布，无脏黑边）',
          style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: subColor),
        ),
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: ScriptingVNodeRenderer(
            node: _buildShadowCardNode(isDark: isDark),
            engine: engine,
            tier: tier,
          ),
        ),
      ],
    ),
  );
}

void main() {
  group('R33-B1 ScriptingVNodeRenderer iOS 27 3-tier Liquid Glass', () {
    testWidgets('toast capsule upgrades to 3-tier glass and removes heavy shadow',
        (tester) async {
      final engine = _createTestEngine();

      for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
        for (final brightness in [Brightness.light, Brightness.dark]) {
          await tester.pumpWidget(
            _wrapHost(
              brightness: brightness,
              scopeTier: tier,
              child: ScriptingVNodeRenderer(
                node: _buildToastHostNode(),
                engine: engine,
                tier: tier,
              ),
            ),
          );
          await tester.pumpAndSettle();

          final pillFinder = find.byKey(const ValueKey('scripting-toast-pill'));
          expect(pillFinder, findsOneWidget);
          final surface = tester.widget<ScriptingIos27GlassSurface>(pillFinder);
          expect(surface.tier, tier);
          expect(surface.isPill, isTrue);
          expect(surface.elevatedShadow, isFalse);
          expect(
            find.descendant(of: pillFinder, matching: find.byType(GrassBagGlass)),
            findsOneWidget,
          );
        }
      }

      // Custom cornerRadius & explicit color are preserved cleanly
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          scopeTier: GrassBagGlassTier.liquid,
          child: ScriptingVNodeRenderer(
            node: _buildToastHostNode(
              backgroundColor: '#0A84FF',
              cornerRadius: 12,
            ),
            engine: engine,
            tier: GrassBagGlassTier.liquid,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final customSurface = tester.widget<ScriptingIos27GlassSurface>(
        find.byKey(const ValueKey('scripting-toast-pill')),
      );
      expect(customSurface.isPill, isFalse);
      expect(customSurface.borderRadius, BorderRadius.circular(12));
      expect(customSurface.tintColor, isNotNull);

      // Solid / reduceTransparency / highContrast degrade cleanly with zero GrassBagGlass
      for (final c in [
        (tier: GrassBagGlassTier.solid, rt: false, hc: false),
        (tier: GrassBagGlassTier.liquid, rt: true, hc: false),
        (tier: GrassBagGlassTier.liquid, rt: false, hc: true),
      ]) {
        await tester.pumpWidget(
          _wrapHost(
            brightness: Brightness.dark,
            scopeTier: c.tier,
            reduceTransparency: c.rt,
            highContrast: c.hc,
            mqHighContrast: c.hc,
            child: ScriptingVNodeRenderer(
              node: _buildToastHostNode(),
              engine: engine,
              tier: c.tier,
            ),
          ),
        );
        await tester.pumpAndSettle();
        final pillFinder = find.byKey(const ValueKey('scripting-toast-pill'));
        expect(
          find.descendant(of: pillFinder, matching: find.byType(GrassBagGlass)),
          findsNothing,
        );
        final dec = tester
            .widget<DecoratedBox>(
              find
                  .descendant(of: pillFinder, matching: find.byType(DecoratedBox))
                  .first,
            )
            .decoration as ShapeDecoration;
        expect(dec.shadows, isNull);
      }
    });

    testWidgets(
        'LiveActivityUI Dynamic Island stays obsidian dark with 3-tier glass & a11y',
        (tester) async {
      final engine = _createTestEngine();

      // Liquid & frosted in both Light and Dark host keep dark theme for white fg contrast
      for (final brightness in [Brightness.light, Brightness.dark]) {
        for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
          await tester.pumpWidget(
            _wrapHost(
              brightness: brightness,
              scopeTier: tier,
              child: ScriptingVNodeRenderer(
                node: _buildLiveActivityNode(),
                engine: engine,
                tier: tier,
              ),
            ),
          );
          await tester.pumpAndSettle();
          final islandFinder =
              find.byKey(const ValueKey('scripting-live-activity-island'));
          expect(islandFinder, findsOneWidget);
          final surface = tester.widget<ScriptingIos27GlassSurface>(islandFinder);
          expect(surface.tier, tier);
          expect(surface.theme?.isDark, isTrue);
          expect(surface.elevatedShadow, isFalse);
          expect(surface.tintColor, isNotNull);
          expect(surface.tintColor!.a, lessThan(0.85));
          expect(
            find.descendant(of: islandFinder, matching: find.byType(GrassBagGlass)),
            findsOneWidget,
          );
        }
      }

      // Solid & highContrast drop GrassBagGlass and stay obsidian dark solid
      for (final hc in [false, true]) {
        await tester.pumpWidget(
          _wrapHost(
            brightness: Brightness.light,
            scopeTier: hc ? GrassBagGlassTier.liquid : GrassBagGlassTier.solid,
            highContrast: hc,
            mqHighContrast: hc,
            reduceTransparency: !hc,
            child: ScriptingVNodeRenderer(
              node: _buildLiveActivityNode(),
              engine: engine,
              tier: hc ? GrassBagGlassTier.liquid : GrassBagGlassTier.solid,
            ),
          ),
        );
        await tester.pumpAndSettle();
        final islandFinder =
            find.byKey(const ValueKey('scripting-live-activity-island'));
        expect(
          find.descendant(of: islandFinder, matching: find.byType(GrassBagGlass)),
          findsNothing,
        );
        final dec = tester
            .widget<DecoratedBox>(
              find
                  .descendant(of: islandFinder, matching: find.byType(DecoratedBox))
                  .first,
            )
            .decoration as ShapeDecoration;
        expect(dec.color!.computeLuminance(), lessThan(0.20));
        expect(dec.shadows, isNull);
      }
    });

    testWidgets(
        'ControlGroup uses 3-tier liquid glass surface and degrades gracefully',
        (tester) async {
      final engine = _createTestEngine();

      for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
        await tester.pumpWidget(
          _wrapHost(
            brightness: Brightness.light,
            scopeTier: tier,
            child: ScriptingVNodeRenderer(
              node: _buildControlGroupNode(),
              engine: engine,
              tier: tier,
            ),
          ),
        );
        await tester.pumpAndSettle();
        final cgFinder = find.byKey(const ValueKey('scripting-control-group'));
        expect(cgFinder, findsOneWidget);
        final surface = tester.widget<ScriptingIos27GlassSurface>(cgFinder);
        expect(surface.tier, tier);
        expect(surface.elevatedShadow, isFalse);
        expect(
          find.descendant(of: cgFinder, matching: find.byType(GrassBagGlass)),
          findsOneWidget,
        );
      }

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.dark,
          scopeTier: GrassBagGlassTier.solid,
          reduceTransparency: true,
          highContrast: true,
          mqHighContrast: true,
          child: ScriptingVNodeRenderer(
            node: _buildControlGroupNode(),
            engine: engine,
            tier: GrassBagGlassTier.solid,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final cgFinder = find.byKey(const ValueKey('scripting-control-group'));
      expect(
        find.descendant(of: cgFinder, matching: find.byType(GrassBagGlass)),
        findsNothing,
      );
    });

    testWidgets(
        'legacy Map view removes diagonal gradient & hard border; MapKit badge uses glass pill',
        (tester) async {
      final engine = _createTestEngine();

      for (final brightness in [Brightness.light, Brightness.dark]) {
        await tester.pumpWidget(
          _wrapHost(
            brightness: brightness,
            scopeTier: GrassBagGlassTier.liquid,
            child: ScriptingVNodeRenderer(
              node: _buildMapNode(),
              engine: engine,
              tier: GrassBagGlassTier.liquid,
            ),
          ),
        );
        await tester.pumpAndSettle();

        final mapContainer = tester.widget<Container>(
          find.byKey(const ValueKey('scripting-legacy-map-view')),
        );
        final dec = mapContainer.decoration as BoxDecoration;
        expect(dec.gradient, isNull);
        expect(dec.border, isNull);
        expect(dec.color, isNotNull);

        final badgeFinder =
            find.byKey(const ValueKey('scripting-legacy-map-badge'));
        expect(badgeFinder, findsOneWidget);
        final badge = tester.widget<ScriptingIos27GlassSurface>(badgeFinder);
        expect(badge.isPill, isTrue);
        expect(badge.elevatedShadow, isFalse);
        expect(
          find.descendant(of: badgeFinder, matching: find.byType(GrassBagGlass)),
          findsOneWidget,
        );
      }

      // High contrast adds strong border on non-fullbleed map & solidifies badge
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.dark,
          scopeTier: GrassBagGlassTier.liquid,
          highContrast: true,
          mqHighContrast: true,
          child: ScriptingVNodeRenderer(
            node: _buildMapNode(),
            engine: engine,
            tier: GrassBagGlassTier.liquid,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final mapContainer = tester.widget<Container>(
        find.byKey(const ValueKey('scripting-legacy-map-view')),
      );
      final dec = mapContainer.decoration as BoxDecoration;
      expect(dec.border, isNotNull);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('scripting-legacy-map-badge')),
          matching: find.byType(GrassBagGlass),
        ),
        findsNothing,
      );
    });

    testWidgets(
        'shadow modifier converges alpha by brightness & a11y (direct and ordered ops)',
        (tester) async {
      final engine = _createTestEngine();

      BoxShadow? readFirstBoxShadow() {
        final matches = find.byType(DecoratedBox).evaluate();
        for (final el in matches) {
          final w = el.widget as DecoratedBox;
          final d = w.decoration;
          if (d is BoxDecoration && d.boxShadow != null && d.boxShadow!.isNotEmpty) {
            return d.boxShadow!.first;
          }
        }
        return null;
      }

      const directNode = ScriptingVNode(
        tag: 'VStack',
        props: {
          'background': '#FFFFFF',
          'shadow': true,
        },
        children: [
          ScriptingVNode(tag: 'Text', children: ['Shadow']),
        ],
      );

      // Light mode default shadow is soft (< 0.08)
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          child: ScriptingVNodeRenderer(
            node: directNode,
            engine: engine,
            tier: GrassBagGlassTier.liquid,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final lightShadow = readFirstBoxShadow();
      expect(lightShadow, isNotNull);
      expect(lightShadow!.color.a, lessThanOrEqualTo(0.08));

      // Dark mode default shadow converges cleanly (< 0.11)
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.dark,
          child: ScriptingVNodeRenderer(
            node: directNode,
            engine: engine,
            tier: GrassBagGlassTier.liquid,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final darkShadow = readFirstBoxShadow();
      expect(darkShadow, isNotNull);
      expect(darkShadow!.color.a, lessThanOrEqualTo(0.11));

      // Reduce transparency reduces shadow further
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          reduceTransparency: true,
          child: ScriptingVNodeRenderer(
            node: directNode,
            engine: engine,
            tier: GrassBagGlassTier.liquid,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final rtShadow = readFirstBoxShadow();
      expect(rtShadow, isNotNull);
      expect(rtShadow!.color.a, lessThan(lightShadow.color.a));

      // High contrast removes default shadow completely
      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.dark,
          highContrast: true,
          mqHighContrast: true,
          child: ScriptingVNodeRenderer(
            node: directNode,
            engine: engine,
            tier: GrassBagGlassTier.liquid,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(readFirstBoxShadow(), isNull);

      // Ordered modifiers chain `case 'shadow'` also converges & respects highContrast
      const orderedNode = ScriptingVNode(
        tag: 'VStack',
        props: {
          'modifiers': {
            '__gb_modifiers_ops__': [
              {
                'name': 'shadow',
                'value': {'radius': 10},
              },
            ],
          },
        },
        children: [
          ScriptingVNode(tag: 'Text', children: ['Ordered Shadow']),
        ],
      );

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          child: ScriptingVNodeRenderer(
            node: orderedNode,
            engine: engine,
            tier: GrassBagGlassTier.liquid,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final orderedLight = readFirstBoxShadow();
      expect(orderedLight, isNotNull);
      expect(orderedLight!.color.a, lessThanOrEqualTo(0.08));

      await tester.pumpWidget(
        _wrapHost(
          brightness: Brightness.light,
          highContrast: true,
          mqHighContrast: true,
          child: ScriptingVNodeRenderer(
            node: orderedNode,
            engine: engine,
            tier: GrassBagGlassTier.liquid,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(readFirstBoxShadow(), isNull);
    });
  });

  testWidgets('optional 2x visual screenshot export (GB_SCREENSHOT_DIR)',
      (tester) async {
    final dir = Platform.environment['GB_SCREENSHOT_DIR'];
    if (dir == null || dir.trim().isEmpty) return;
    final prefix = Platform.environment['GB_SCREENSHOT_PREFIX'] ?? 'after';

    await tester.runAsync(_loadPreviewFontsIfPresent);
    tester.view.physicalSize = const Size(900, 1760);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);

    final engine = _createTestEngine();
    final variants = [
      (
        name: '$prefix-light.png',
        title: '${prefix.toUpperCase()} · Light · Liquid Glass (浅色三档液态玻璃)',
        brightness: Brightness.light,
        tier: GrassBagGlassTier.liquid,
        hc: false,
        rt: false,
      ),
      (
        name: '$prefix-dark.png',
        title: '${prefix.toUpperCase()} · Dark · Liquid Glass (深色三档液态玻璃)',
        brightness: Brightness.dark,
        tier: GrassBagGlassTier.liquid,
        hc: false,
        rt: false,
      ),
      (
        name: '$prefix-frosted-light.png',
        title: '${prefix.toUpperCase()} · Light · Frosted Tier (磨砂档)',
        brightness: Brightness.light,
        tier: GrassBagGlassTier.frosted,
        hc: false,
        rt: false,
      ),
      (
        name: '$prefix-solid-light.png',
        title: '${prefix.toUpperCase()} · Light · Solid Tier (实体档)',
        brightness: Brightness.light,
        tier: GrassBagGlassTier.solid,
        hc: false,
        rt: true,
      ),
      (
        name: '$prefix-hc-dark.png',
        title: '${prefix.toUpperCase()} · Dark · High Contrast (无障碍高对比)',
        brightness: Brightness.dark,
        tier: GrassBagGlassTier.liquid,
        hc: true,
        rt: false,
      ),
    ];

    for (final v in variants) {
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapHost(
          brightness: v.brightness,
          scopeTier: v.tier,
          highContrast: v.hc,
          reduceTransparency: v.rt,
          mqHighContrast: v.hc,
          viewport: const Size(450, 880),
          child: RepaintBoundary(
            key: key,
            child: _buildShowcaseCard(
              title: v.title,
              brightness: v.brightness,
              tier: v.tier,
              engine: engine,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final img = await boundary.toImage(pixelRatio: 2.0);
        final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
        img.dispose();
        Directory(dir).createSync(recursive: true);
        File('$dir/${v.name}')
            .writeAsBytesSync(bytes!.buffer.asUint8List(), flush: true);
      });
    }
  });
}
