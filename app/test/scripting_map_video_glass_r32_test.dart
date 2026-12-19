import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui_adapter/mini_app_theme.dart';
import 'package:grassbag/ui_adapter/scripting_modern_components.dart';
import 'package:grassbag/ui_adapter/scripting_navigation_shell.dart';

const _sampleCenter = ScriptingMapCoordinate(
  latitude: 31.2304,
  longitude: 121.4737,
);

const _sampleMarkers = <ScriptingMapMarker>[
  ScriptingMapMarker(
    id: 'bund',
    coordinate: ScriptingMapCoordinate(
      latitude: 31.2360,
      longitude: 121.4740,
    ),
    title: '外滩观景平台',
    subtitle: '黄浦区中山东一路 · 距离 1.2 km',
    icon: CupertinoIcons.sparkles,
    color: Color(0xFF007AFF),
  ),
  ScriptingMapMarker(
    id: 'park',
    coordinate: ScriptingMapCoordinate(
      latitude: 31.2245,
      longitude: 121.4540,
    ),
    title: '人民广场',
    icon: CupertinoIcons.tree,
    color: Color(0xFF34C759),
  ),
  ScriptingMapMarker(
    id: 'tower',
    coordinate: ScriptingMapCoordinate(
      latitude: 31.2395,
      longitude: 121.4995,
    ),
    title: '东方明珠',
    icon: CupertinoIcons.building_2_fill,
    color: Color(0xFFFF3B30),
  ),
];

const _samplePolylines = <ScriptingMapPolyline>[
  ScriptingMapPolyline(
    points: [
      ScriptingMapCoordinate(latitude: 31.2245, longitude: 121.4540),
      ScriptingMapCoordinate(latitude: 31.2360, longitude: 121.4740),
      ScriptingMapCoordinate(latitude: 31.2395, longitude: 121.4995),
    ],
    color: Color(0xFF007AFF),
    strokeWidth: 3.5,
  ),
];

const _sampleCircles = <ScriptingMapCircle>[
  ScriptingMapCircle(
    center: ScriptingMapCoordinate(latitude: 31.2360, longitude: 121.4740),
    radiusMeters: 420,
    fillColor: Color(0x28007AFF),
    strokeColor: Color(0xFF007AFF),
  ),
];

Widget _wrapHost({
  required Widget child,
  Brightness brightness = Brightness.light,
  GrassBagGlassTier scopeTier = GrassBagGlassTier.liquid,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool mqHighContrast = false,
  bool useMiniAppThemeScope = true,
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

  Widget body = Scaffold(body: Center(child: child));
  if (useMiniAppThemeScope) {
    body = MiniAppThemeScope(theme: miniTheme, child: body);
  }
  body = GrassBagGlassTierScope(tier: scopeTier, child: body);

  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: themeData,
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(420, 620),
        devicePixelRatio: 2.0,
        highContrast: mqHighContrast,
      ),
      child: body,
    ),
  );
}

class _RichCinemaPosterPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color(0xFF1A2952),
            Color(0xFF5D3468),
            Color(0xFFD95A5E),
            Color(0xFFF39C52),
            Color(0xFF18364E),
          ],
          stops: [0.0, 0.28, 0.56, 0.74, 1.0],
        ).createShader(rect),
    );
    final sunCenter = Offset(size.width * 0.55, size.height * 0.48);
    canvas.drawCircle(
      sunCenter,
      size.height * 0.36,
      Paint()
        ..shader = RadialGradient(
          colors: [
            const Color(0xFFFFE59E).withValues(alpha: 0.95),
            const Color(0xFFFF8F5A).withValues(alpha: 0.52),
            Colors.transparent,
          ],
          stops: const [0.0, 0.45, 1.0],
        ).createShader(
          Rect.fromCircle(center: sunCenter, radius: size.height * 0.36),
        ),
    );
    final farRidge = Path()
      ..moveTo(0, size.height * 0.68)
      ..lineTo(size.width * 0.18, size.height * 0.44)
      ..lineTo(size.width * 0.36, size.height * 0.58)
      ..lineTo(size.width * 0.58, size.height * 0.39)
      ..lineTo(size.width * 0.79, size.height * 0.54)
      ..lineTo(size.width, size.height * 0.42)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(
      farRidge,
      Paint()..color = const Color(0xFF28436A).withValues(alpha: 0.70),
    );
    final nearRidge = Path()
      ..moveTo(0, size.height * 0.78)
      ..quadraticBezierTo(
        size.width * 0.24,
        size.height * 0.60,
        size.width * 0.48,
        size.height * 0.74,
      )
      ..quadraticBezierTo(
        size.width * 0.74,
        size.height * 0.84,
        size.width,
        size.height * 0.64,
      )
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(
      nearRidge,
      Paint()..color = const Color(0xFF0E1D2F).withValues(alpha: 0.86),
    );
    final waterPaint = Paint()..strokeCap = StrokeCap.round;
    final rng = math.Random(42);
    for (var i = 0; i < 30; i++) {
      final y = size.height * (0.71 + i * 0.010);
      final w = 32.0 + rng.nextDouble() * 98.0;
      final cx = size.width * (0.10 + rng.nextDouble() * 0.80);
      waterPaint
        ..color = Color.lerp(
          const Color(0xFFFFD37C),
          const Color(0xFF56D2F5),
          rng.nextDouble(),
        )!
            .withValues(alpha: 0.38 + rng.nextDouble() * 0.34)
        ..strokeWidth = 2.4 + rng.nextDouble() * 2.8;
      canvas.drawLine(Offset(cx - w / 2, y), Offset(cx + w / 2, y), waterPaint);
    }
    for (var i = 0; i < 20; i++) {
      final bx = size.width * (0.08 + rng.nextDouble() * 0.84);
      final by = size.height * (0.58 + rng.nextDouble() * 0.34);
      final r = 2.6 + rng.nextDouble() * 5.0;
      canvas.drawCircle(
        Offset(bx, by),
        r,
        Paint()
          ..color = (i.isEven ? const Color(0xFFFFD88A) : const Color(0xFF7BE3FF))
              .withValues(alpha: 0.50 + rng.nextDouble() * 0.35),
      );
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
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

void main() {
  group('R32-B1 ScriptingMapView Liquid Glass & marker pills', () {
    testWidgets('delegates HUD badge, controls, and callout to ScriptingIos27GlassSurface',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          child: const ScriptingMapView(
            region: ScriptingMapRegion(center: _sampleCenter),
            markers: _sampleMarkers,
            polylines: _samplePolylines,
            circles: _sampleCircles,
            selectedMarkerId: 'bund',
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 3 floating surfaces: top-left coordinate badge, top-right zoom pill, bottom callout.
      final surfaces = tester
          .widgetList<ScriptingIos27GlassSurface>(
            find.descendant(
              of: find.byType(ScriptingMapView),
              matching: find.byType(ScriptingIos27GlassSurface),
            ),
          )
          .toList();
      expect(surfaces.length, 3);
      expect(surfaces.where((s) => s.isPill).length, 1);
      expect(
        surfaces.any((s) => s.borderRadius == BorderRadius.circular(12)),
        isTrue,
      );
      expect(
        surfaces.any((s) => s.borderRadius == BorderRadius.circular(16)),
        isTrue,
      );

      // Zero legacy hand-written BackdropFilter remains inside ScriptingMapView.
      expect(
        find.descendant(
          of: find.byType(ScriptingMapView),
          matching: find.byType(GrassBagGlass),
        ),
        findsNWidgets(3),
      );
    });

    testWidgets('supports liquid / frosted / solid tiers cleanly', (tester) async {
      for (final tier in [
        GrassBagGlassTier.liquid,
        GrassBagGlassTier.frosted,
        GrassBagGlassTier.solid,
      ]) {
        await tester.pumpWidget(
          _wrapHost(
            scopeTier: tier,
            child: ScriptingMapView(
              tier: tier,
              region: const ScriptingMapRegion(center: _sampleCenter),
              markers: _sampleMarkers,
              selectedMarkerId: 'bund',
            ),
          ),
        );
        await tester.pumpAndSettle();

        final glasses = tester
            .widgetList<GrassBagGlass>(
              find.descendant(
                of: find.byType(ScriptingMapView),
                matching: find.byType(GrassBagGlass),
              ),
            )
            .toList();

        if (tier == GrassBagGlassTier.solid) {
          expect(glasses, isEmpty);
          expect(
            find.descendant(
              of: find.byType(ScriptingMapView),
              matching: find.byType(BackdropFilter),
            ),
            findsNothing,
          );
        } else {
          expect(glasses.length, 3);
          for (final g in glasses) {
            expect(g.tier, tier);
          }
        }
      }
    });

    testWidgets('ambient solid scope overrides default liquid widget tier',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          scopeTier: GrassBagGlassTier.solid,
          useMiniAppThemeScope: false,
          child: const ScriptingMapView(
            region: ScriptingMapRegion(center: _sampleCenter),
            markers: _sampleMarkers,
            selectedMarkerId: 'bund',
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byType(ScriptingMapView),
          matching: find.byType(GrassBagGlass),
        ),
        findsNothing,
      );
    });

    testWidgets('marker title pills drop hard border & shadow in standard mode, keep crisp border in highContrast',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          child: const ScriptingMapView(
            region: ScriptingMapRegion(center: _sampleCenter),
            markers: _sampleMarkers,
          ),
        ),
      );
      await tester.pumpAndSettle();

      final standardLabel = tester.widget<Container>(
        find.byKey(const ValueKey('scripting-map-marker-label-bund')),
      );
      final standardDec = standardLabel.decoration! as BoxDecoration;
      expect(standardDec.border, isNull);
      expect(standardDec.boxShadow, isNull);

      await tester.pumpWidget(
        _wrapHost(
          highContrast: true,
          mqHighContrast: true,
          child: const ScriptingMapView(
            region: ScriptingMapRegion(center: _sampleCenter),
            markers: _sampleMarkers,
            selectedMarkerId: 'bund',
          ),
        ),
      );
      await tester.pumpAndSettle();

      final hcLabel = tester.widget<Container>(
        find.byKey(const ValueKey('scripting-map-marker-label-bund')),
      );
      final hcDec = hcLabel.decoration! as BoxDecoration;
      expect(hcDec.border, isNotNull);
      expect(hcDec.boxShadow, isNull);

      // High contrast degrades all floating map glass surfaces to solid.
      expect(
        find.descendant(
          of: find.byType(ScriptingMapView),
          matching: find.byType(GrassBagGlass),
        ),
        findsNothing,
      );
    });

    testWidgets('reduceTransparency degrades map chrome to solid surface',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          reduceTransparency: true,
          child: const ScriptingMapView(
            region: ScriptingMapRegion(center: _sampleCenter),
            markers: _sampleMarkers,
            selectedMarkerId: 'bund',
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.descendant(
          of: find.byType(ScriptingMapView),
          matching: find.byType(GrassBagGlass),
        ),
        findsNothing,
      );
      final label = tester.widget<Container>(
        find.byKey(const ValueKey('scripting-map-marker-label-bund')),
      );
      final dec = label.decoration! as BoxDecoration;
      expect(dec.color!.a, 1.0);
    });
  });

  group('R32-B1 ScriptingVideoPlayerView Liquid Glass & dark-chrome guardrails', () {
    testWidgets('migrates center play button and AVKit control capsule to ScriptingIos27GlassSurface',
        (tester) async {
      await tester.pumpWidget(
        _wrapHost(
          child: ScriptingVideoPlayerView(
            title: '黄昏海湾航拍',
            posterBuilder: (_) => CustomPaint(
              painter: _RichCinemaPosterPainter(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final centerSurface = tester.widget<ScriptingIos27GlassSurface>(
        find.descendant(
          of: find.byKey(const ValueKey('scripting-video-center-play')),
          matching: find.byType(ScriptingIos27GlassSurface),
        ),
      );
      expect(centerSurface.isCircle, isTrue);
      expect(centerSurface.width, 60);
      expect(centerSurface.height, 60);
      expect(centerSurface.tintColor, isNotNull);
      expect(centerSurface.tintColor!.a, lessThan(0.55));

      final controlSurface = tester.widget<ScriptingIos27GlassSurface>(
        find.byKey(const ValueKey('scripting-video-controls')),
      );
      expect(controlSurface.borderRadius, BorderRadius.circular(18));
      expect(controlSurface.tintColor, isNotNull);
      expect(controlSurface.tintColor!.a, lessThan(0.55));

      expect(
        find.descendant(
          of: find.byType(ScriptingVideoPlayerView),
          matching: find.byType(GrassBagGlass),
        ),
        findsNWidgets(2),
      );
    });

    testWidgets('supports liquid / frosted / solid tiers and keeps solid chrome dark in light mode',
        (tester) async {
      for (final tier in [
        GrassBagGlassTier.liquid,
        GrassBagGlassTier.frosted,
        GrassBagGlassTier.solid,
      ]) {
        await tester.pumpWidget(
          _wrapHost(
            brightness: Brightness.light,
            scopeTier: tier,
            child: ScriptingVideoPlayerView(
              tier: tier,
              title: '黄昏海湾航拍',
              posterBuilder: (_) => CustomPaint(
                painter: _RichCinemaPosterPainter(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final glasses = tester
            .widgetList<GrassBagGlass>(
              find.descendant(
                of: find.byType(ScriptingVideoPlayerView),
                matching: find.byType(GrassBagGlass),
              ),
            )
            .toList();

        if (tier == GrassBagGlassTier.solid) {
          expect(glasses, isEmpty);
          expect(
            find.descendant(
              of: find.byType(ScriptingVideoPlayerView),
              matching: find.byType(BackdropFilter),
            ),
            findsNothing,
          );
          final controlsBox = tester.widget<DecoratedBox>(
            find.descendant(
              of: find.byKey(const ValueKey('scripting-video-controls')),
              matching: find.byType(DecoratedBox),
            ).first,
          );
          final dec = controlsBox.decoration as ShapeDecoration;
          expect(dec.color, isNotNull);
          expect(dec.color!.computeLuminance(), lessThan(0.20));
        } else {
          expect(glasses.length, 2);
          for (final g in glasses) {
            expect(g.tier, tier);
          }
        }
      }
    });

    testWidgets('highContrast and reduceTransparency degrade VideoPlayer overlays to dark solid surfaces',
        (tester) async {
      for (final (hc, rt) in [(true, false), (false, true)]) {
        await tester.pumpWidget(
          _wrapHost(
            brightness: Brightness.light,
            highContrast: hc,
            reduceTransparency: rt,
            mqHighContrast: hc,
            child: ScriptingVideoPlayerView(
              title: '黄昏海湾航拍',
              posterBuilder: (_) => CustomPaint(
                painter: _RichCinemaPosterPainter(),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.descendant(
            of: find.byType(ScriptingVideoPlayerView),
            matching: find.byType(GrassBagGlass),
          ),
          findsNothing,
        );
        final controlsBox = tester.widget<DecoratedBox>(
          find.descendant(
            of: find.byKey(const ValueKey('scripting-video-controls')),
            matching: find.byType(DecoratedBox),
          ).first,
        );
        final dec = controlsBox.decoration as ShapeDecoration;
        expect(dec.color!.computeLuminance(), lessThan(0.20));
        if (hc) {
          expect(dec.shadows, isNull);
        }
      }
    });
  });

  testWidgets('optional 2x visual screenshot export (GB_SCREENSHOT_DIR)',
      (tester) async {
    final dir = Platform.environment['GB_SCREENSHOT_DIR'];
    if (dir == null || dir.trim().isEmpty) return;

    await tester.runAsync(_loadPreviewFontsIfPresent);
    tester.view.physicalSize = const Size(840, 1240);
    tester.view.devicePixelRatio = 2.0;
    addTearDown(tester.view.reset);

    final variants = [
      (
        name: 'after-light.png',
        label: 'AFTER · Light · Liquid Glass (三档光学玻璃)',
        brightness: Brightness.light,
        tier: GrassBagGlassTier.liquid,
        hc: false,
      ),
      (
        name: 'after-dark.png',
        label: 'AFTER · Dark · Liquid Glass (三档光学玻璃)',
        brightness: Brightness.dark,
        tier: GrassBagGlassTier.liquid,
        hc: false,
      ),
      (
        name: 'after-frosted-light.png',
        label: 'AFTER · Light · Frosted Tier (磨砂档)',
        brightness: Brightness.light,
        tier: GrassBagGlassTier.frosted,
        hc: false,
      ),
      (
        name: 'after-solid-light.png',
        label: 'AFTER · Light · Solid Tier (零模糊实体档)',
        brightness: Brightness.light,
        tier: GrassBagGlassTier.solid,
        hc: false,
      ),
      (
        name: 'after-highcontrast-dark.png',
        label: 'AFTER · Dark · High Contrast (无障碍高对比)',
        brightness: Brightness.dark,
        tier: GrassBagGlassTier.liquid,
        hc: true,
      ),
    ];

    for (final v in variants) {
      final isDark = v.brightness == Brightness.dark;
      final key = GlobalKey();
      await tester.pumpWidget(
        _wrapHost(
          brightness: v.brightness,
          scopeTier: v.tier,
          highContrast: v.hc,
          mqHighContrast: v.hc,
          child: RepaintBoundary(
            key: key,
            child: Container(
              width: 420,
              padding: const EdgeInsets.all(16),
              color: isDark ? const Color(0xFF0E1014) : const Color(0xFFF2F2F7),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    v.label,
                    style: TextStyle(
                      fontFamily: 'SF Pro Text',
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: isDark ? Colors.white : const Color(0xFF1C1C1E),
                    ),
                  ),
                  const SizedBox(height: 10),
                  ScriptingMapView(
                    height: 248,
                    tier: v.tier,
                    region: const ScriptingMapRegion(
                      center: _sampleCenter,
                      latitudeDelta: 0.04,
                      longitudeDelta: 0.04,
                    ),
                    selectedMarkerId: 'bund',
                    markers: _sampleMarkers,
                    polylines: _samplePolylines,
                    circles: _sampleCircles,
                  ),
                  const SizedBox(height: 14),
                  ScriptingVideoPlayerView(
                    title: '黄昏海湾航拍 · 4K HDR',
                    subtitle: 'Apple AVKit · 悬浮播放控件',
                    duration: const Duration(minutes: 2, seconds: 48),
                    initialPosition: const Duration(seconds: 64),
                    tier: v.tier,
                    posterBuilder: (_) => CustomPaint(
                      painter: _RichCinemaPosterPainter(),
                    ),
                  ),
                ],
              ),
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
