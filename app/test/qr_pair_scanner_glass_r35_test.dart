import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/qr_pair_scanner_page.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityScope;
import 'package:mobile_scanner/mobile_scanner.dart';
// ignore: implementation_imports
import 'package:mobile_scanner/src/method_channel/mobile_scanner_method_channel.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _captureStage = String.fromEnvironment('QR_SCANNER_R35_STAGE');
const String _captureOutDir = String.fromEnvironment('QR_SCANNER_R35_OUT');

/// Realistic, richly detailed camera viewfinder scene simulating pointing an
/// iPhone camera at a desktop display showing a GrassBag QR pairing sheet,
/// with warm desk lighting, cyan/indigo/amber bokeh, and vivid colors behind
/// the top HUD pills, inline toast pill, and bottom action dock.
class _SimulatedCameraViewfinder extends StatelessWidget {
  const _SimulatedCameraViewfinder();

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _SimulatedCameraPainter(),
      child: const SizedBox.expand(),
    );
  }
}

class _SimulatedCameraPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color(0xFF1F3B5C),
            Color(0xFF17273C),
            Color(0xFF2E2238),
            Color(0xFF3E291F),
          ],
        ).createShader(Offset.zero & size),
    );

    void drawBokeh(Offset c, double r, Color color) {
      canvas.drawCircle(
        c,
        r,
        Paint()
          ..shader = RadialGradient(
            colors: [color, color.withValues(alpha: 0.0)],
          ).createShader(Rect.fromCircle(center: c, radius: r)),
      );
    }

    drawBokeh(Offset(w * 0.14, h * 0.08), 88, const Color(0xCC2DD4BF));
    drawBokeh(Offset(w * 0.50, h * 0.07), 110, const Color(0xCCF59E0B));
    drawBokeh(Offset(w * 0.86, h * 0.09), 92, const Color(0xCCF43F5E));
    drawBokeh(Offset(w * 0.18, h * 0.30), 120, const Color(0x8838BDF8));
    drawBokeh(Offset(w * 0.84, h * 0.34), 130, const Color(0x88A78BFA));
    drawBokeh(Offset(w * 0.20, h * 0.78), 115, const Color(0xCC10B981));
    drawBokeh(Offset(w * 0.52, h * 0.84), 125, const Color(0xCCF97316));
    drawBokeh(Offset(w * 0.82, h * 0.86), 118, const Color(0xCC3B82F6));
    drawBokeh(Offset(w * 0.32, h * 0.92), 95, const Color(0xBBE879F9));

    final stripePaint = Paint()..style = PaintingStyle.fill;
    final topStripeColors = [
      const Color(0x9938BDF8),
      const Color(0x99FBBF24),
      const Color(0x99FB7185),
      const Color(0x9934D399),
    ];
    for (var i = 0; i < 16; i++) {
      stripePaint.color = topStripeColors[i % topStripeColors.length];
      canvas.drawRect(
        Rect.fromLTWH(i * (w / 16), h * 0.03, w / 28, h * 0.10),
        stripePaint,
      );
    }

    final deskTop = h * 0.72;
    canvas.drawRect(
      Rect.fromLTRB(0, deskTop, w, h),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x55293548), Color(0xBB1E293B)],
        ).createShader(Rect.fromLTRB(0, deskTop, w, h)),
    );
    for (var i = 0; i < 14; i++) {
      final kx = 14.0 + i * ((w - 28.0) / 14.0);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(kx, h * 0.80, (w - 28.0) / 14.0 - 4, 24),
          const Radius.circular(4),
        ),
        Paint()
          ..color = (i.isEven ? const Color(0xFFE2E8F0) : const Color(0xFF38BDF8))
              .withValues(alpha: 0.42),
      );
    }
    for (var i = 0; i < 10; i++) {
      final kx = 26.0 + i * ((w - 52.0) / 10.0);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(kx, h * 0.85, (w - 52.0) / 10.0 - 5, 22),
          const Radius.circular(4),
        ),
        Paint()
          ..color = (i % 3 == 0 ? const Color(0xFFF59E0B) : const Color(0xFFF8FAFC))
              .withValues(alpha: 0.46),
      );
    }

    final laptopRect = Rect.fromCenter(
      center: Offset(w / 2, h / 2 - 26),
      width: math.min(w * 0.84, 340),
      height: math.min(w * 0.84, 340) * 0.92,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(laptopRect, const Radius.circular(18)),
      Paint()..color = const Color(0xFF0F172A),
    );
    final screenRect = laptopRect.deflate(10);
    canvas.drawRRect(
      RRect.fromRectAndRadius(screenRect, const Radius.circular(12)),
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFF8FAFC), Color(0xFFE0F2FE)],
        ).createShader(screenRect),
    );

    final qrSize = math.min(screenRect.width, screenRect.height) * 0.62;
    final qrRect = Rect.fromCenter(
      center: screenRect.center,
      width: qrSize,
      height: qrSize,
    );
    const modules = 21;
    final cell = qrSize / modules;
    final darkPaint = Paint()..color = const Color(0xFF0F172A);

    bool isFinder(int r, int c, int r0, int c0) {
      final dr = r - r0;
      final dc = c - c0;
      if (dr < 0 || dr > 6 || dc < 0 || dc > 6) return false;
      if (dr == 0 || dr == 6 || dc == 0 || dc == 6) return true;
      return dr >= 2 && dr <= 4 && dc >= 2 && dc <= 4;
    }

    for (var r = 0; r < modules; r++) {
      for (var c = 0; c < modules; c++) {
        final inTL = r < 8 && c < 8;
        final inTR = r < 8 && c >= modules - 8;
        final inBL = r >= modules - 8 && c < 8;
        bool fill = false;
        if (inTL) {
          fill = isFinder(r, c, 0, 0);
        } else if (inTR) {
          fill = isFinder(r, c, 0, modules - 7);
        } else if (inBL) {
          fill = isFinder(r, c, modules - 7, 0);
        } else {
          final hash = ((r * 73856093) ^ (c * 19349663) ^ 0x5A5A) & 0xFF;
          fill = hash > 122;
        }
        if (fill) {
          canvas.drawRect(
            Rect.fromLTWH(
              qrRect.left + c * cell,
              qrRect.top + r * cell,
              cell + 0.3,
              cell + 0.3,
            ),
            darkPaint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SimulatedCameraPainter oldDelegate) => false;
}

class _FakeMobileScannerPlatform extends MethodChannelMobileScanner {
  _FakeMobileScannerPlatform({
    this.simulateError,
    this.torchState = TorchState.off,
  });

  final MobileScannerException? simulateError;
  final TorchState torchState;

  final StreamController<BarcodeCapture?> _barcodesCtrl =
      StreamController<BarcodeCapture?>.broadcast();
  final StreamController<TorchState> _torchCtrl =
      StreamController<TorchState>.broadcast();
  final StreamController<double> _zoomCtrl =
      StreamController<double>.broadcast();
  final StreamController<DeviceOrientation> _orientCtrl =
      StreamController<DeviceOrientation>.broadcast();

  void emitBarcode(String rawValue) {
    _barcodesCtrl.add(
      BarcodeCapture(
        barcodes: [Barcode(rawValue: rawValue, format: BarcodeFormat.qrCode)],
      ),
    );
  }

  @override
  Stream<BarcodeCapture?> get barcodesStream => _barcodesCtrl.stream;

  @override
  Stream<TorchState> get torchStateStream => _torchCtrl.stream;

  @override
  Stream<double> get zoomScaleStateStream => _zoomCtrl.stream;

  @override
  Stream<DeviceOrientation> get deviceOrientationChangedStream =>
      _orientCtrl.stream;

  @override
  Widget buildCameraView() => const SizedBox(
        width: 1080,
        height: 1920,
        child: _SimulatedCameraViewfinder(),
      );

  @override
  Future<MobileScannerViewAttributes> start(StartOptions startOptions) async {
    await Future<void>.delayed(const Duration(milliseconds: 10));
    if (simulateError != null) {
      throw simulateError!;
    }
    _torchCtrl.add(torchState);
    return MobileScannerViewAttributes(
      cameraDirection: CameraFacing.back,
      currentTorchMode: torchState,
      size: const Size(1080, 1920),
      numberOfCameras: 1,
      initialDeviceOrientation: DeviceOrientation.portraitUp,
    );
  }

  @override
  Future<void> stop({bool force = false}) async {}

  @override
  Future<void> pause({bool force = false}) async {}

  @override
  Future<void> toggleTorch() async {}

  @override
  Future<void> dispose() async {
    await _barcodesCtrl.close();
    await _torchCtrl.close();
    await _zoomCtrl.close();
    await _orientCtrl.close();
  }
}

Future<void> _saveRepaintPng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String path,
) async {
  final boundary =
      boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final bytes = await tester.runAsync(() async {
    final img = await boundary.toImage(pixelRatio: 2.0);
    try {
      final bd = await img.toByteData(format: ui.ImageByteFormat.png);
      return bd!.buffer.asUint8List();
    } finally {
      img.dispose();
    }
  });
  final file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(bytes!);
}

Future<void> _loadCaptureFonts() async {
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

Future<void> _runWithScanner(
  WidgetTester tester, {
  required _FakeMobileScannerPlatform fakePlatform,
  required GrassBagGlassTier tier,
  required Future<void> Function(_FakeMobileScannerPlatform fake) body,
  GlobalKey? captureKey,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool reduceMotion = true,
  GrassBagAccent accent = GrassBagAccent.teal,
}) async {
  final prevPlatform = MobileScannerPlatform.instance;
  MobileScannerPlatform.instance = fakePlatform;
  debugDefaultTargetPlatformOverride = TargetPlatform.iOS;

  tester.view.physicalSize = const Size(390 * 2, 844 * 2);
  tester.view.devicePixelRatio = 2.0;

  final container = ProviderContainer();
  container.read(appProvider.notifier).setGlassTier(tier);
  container.read(appProvider.notifier).setAccent(accent);
  final tokens = GrassBagTokens.resolve(
    accent,
    Brightness.dark,
    highContrast: highContrast,
  );

  try {
    final page = captureKey != null
        ? RepaintBoundary(key: captureKey, child: const QrPairScannerPage())
        : const QrPairScannerPage();
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: GrassBagUiAdapterScope(
          backend: FlutterImpellerUiBackend.instance,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: tokens.toMaterialTheme(),
            builder: (ctx, child) => MediaQuery(
              data: MediaQuery.of(ctx).copyWith(
                size: const Size(390, 844),
                devicePixelRatio: 2.0,
                padding: const EdgeInsets.only(top: 47, bottom: 34),
                highContrast: highContrast,
                disableAnimations: reduceMotion,
              ),
              child: GlassAccessibilityScope(
                reduceTransparency: reduceTransparency || highContrast,
                reduceMotion: reduceMotion,
                child: child ?? const SizedBox.shrink(),
              ),
            ),
            home: page,
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await body(fakePlatform);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 200));
  } finally {
    container.dispose();
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
    MobileScannerPlatform.instance = prevPlatform;
    debugDefaultTargetPlatformOverride = null;
  }
}

void _expectClampBlur(WidgetTester tester, String backdropKey, double expectedSigma) {
  final finder = find.byKey(ValueKey(backdropKey));
  expect(finder, findsOneWidget, reason: 'Expected BackdropFilter $backdropKey');
  final bf = tester.widget<BackdropFilter>(finder);
  expect(
    bf.filter,
    equals(
      ui.ImageFilter.blur(
        sigmaX: expectedSigma,
        sigmaY: expectedSigma,
        tileMode: ui.TileMode.clamp,
      ),
    ),
    reason: '$backdropKey must use blur(sigma: $expectedSigma, tileMode: clamp)',
  );
}

ShapeDecoration _solidDecorationOf(WidgetTester tester, String surfaceKey) {
  final finder = find.byKey(ValueKey(surfaceKey));
  expect(finder, findsOneWidget);
  final widget = tester.widget(finder);
  if (widget is DecoratedBox) {
    return widget.decoration as ShapeDecoration;
  }
  if (widget is Container) {
    return widget.decoration! as ShapeDecoration;
  }
  fail('Expected DecoratedBox or Container for $surfaceKey, got ${widget.runtimeType}');
}

Color _fresnelTintOf(WidgetTester tester, String surfaceKey) {
  final w = tester.widget<GrassBagFresnelGlassSurface>(find.byKey(ValueKey(surfaceKey)));
  return w.tintColor!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    if (_captureStage.isNotEmpty && _captureOutDir.isNotEmpty) {
      await _loadCaptureFonts();
    }
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  group('R35-B2 source-level Liquid Glass invariants', () {
    test('resolves effectiveTier, highContrast, reduceTransparency, and wraps HUD in GrassBagGlassTierScope', () {
      final src = File('lib/ui/common/qr_pair_scanner_page.dart').readAsStringSync();
      expect(src, contains('resolveEffectiveGlassTier(context, tier)'));
      expect(src, contains('MediaQuery.highContrastOf(context)'));
      expect(src, contains('GlassAccessibilityData.of(context).reduceTransparency'));
      expect(src, contains('GrassBagGlassTierScope('));
      expect(src, contains('tileMode: ui.TileMode.clamp'));
      expect(src, contains('ClipRSuperellipse('));
      expect(src, contains('isFrosted ? 22.0 : 18.0'));

      // Legacy hardcoded semi-transparent slabs and dirty shadows must not remain.
      expect(src, isNot(contains('Colors.black.withValues(alpha: 0.46)')));
      expect(src, isNot(contains('Colors.black.withValues(alpha: 0.48)')));
      expect(src, isNot(contains('Colors.black.withValues(alpha: 0.72)')));
      expect(src, isNot(contains('Colors.white.withValues(alpha: 0.09)')));
      expect(src, isNot(contains('BoxShadow(')));

      // R20-B2 contract preserved.
      expect(src, contains('darkTokens.warn.withValues(alpha: 0.22)'));
      expect(src, contains('paintTopSheen: false'));
    });
  });

  group('R35-B2 three-tier camera overlay HUD differentiation', () {
    testWidgets('Liquid tier applies sigma 18 clamp BackdropFilter, Fresnel rim, and ClipRSuperellipse with zero shadows', (tester) async {
      final fake = _FakeMobileScannerPlatform(torchState: TorchState.on);
      await _runWithScanner(
        tester,
        fakePlatform: fake,
        tier: GrassBagGlassTier.liquid,
        body: (f) async {
          f.emitBarcode('https://example.com/not-a-pair');
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          final scope = tester.widget<GrassBagGlassTierScope>(
            find.ancestor(
              of: find.byType(Scaffold),
              matching: find.byType(GrassBagGlassTierScope),
            ).first,
          );
          expect(scope.tier, equals(GrassBagGlassTier.liquid));

          for (final key in const [
            'qr-scanner-back-backdrop',
            'qr-scanner-title-backdrop',
            'qr-scanner-torch-backdrop',
            'qr-scanner-hint-backdrop',
            'qr-scanner-dock-backdrop',
          ]) {
            _expectClampBlur(tester, key, 18.0);
          }

          // Hint pill and bottom dock use ClipRSuperellipse.
          expect(
            find.ancestor(
              of: find.byKey(const ValueKey('qr-scanner-hint-backdrop')),
              matching: find.byType(ClipRSuperellipse),
            ),
            findsOneWidget,
          );
          expect(
            find.ancestor(
              of: find.byKey(const ValueKey('qr-scanner-dock-backdrop')),
              matching: find.byType(ClipRSuperellipse),
            ),
            findsOneWidget,
          );

          // Top circular buttons keep GrassBagGlassCircleButton + Fresnel rim and zero nested BackdropFilters.
          expect(
            find.descendant(
              of: find.byKey(const ValueKey('qr-scanner-back-backdrop')),
              matching: find.byType(BackdropFilter),
            ),
            findsNothing,
          );
          final darkTokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
          final torchBtn = tester.widget<GrassBagGlassCircleButton>(
            find.byKey(const ValueKey('qr-scanner-torch-btn')),
          );
          expect(torchBtn.iconColor, equals(darkTokens.warn));
          expect(torchBtn.tintColor, equals(darkTokens.warn.withValues(alpha: 0.22)));

          // Zero elevation shadows on glass surfaces.
          for (final key in const [
            'qr-scanner-title-pill',
            'qr-scanner-hint-pill',
            'qr-scanner-action-dock',
          ]) {
            final surf = tester.widget<GrassBagFresnelGlassSurface>(
              find.byKey(ValueKey(key)),
            );
            expect(surf.elevated, isFalse);
            expect(surf.paintTopSheen, isFalse);
            expect(surf.tintColor!.a, lessThan(0.50));
          }
        },
      );
    });

    testWidgets('Frosted tier thickens optical tint and increases BackdropFilter sigma to 22 with clamp', (tester) async {
      final liquidAlphas = <String, double>{};
      await _runWithScanner(
        tester,
        fakePlatform: _FakeMobileScannerPlatform(torchState: TorchState.off),
        tier: GrassBagGlassTier.liquid,
        body: (f) async {
          f.emitBarcode('https://example.com/not-a-pair');
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          for (final key in const [
            'qr-scanner-title-pill',
            'qr-scanner-hint-pill',
            'qr-scanner-action-dock',
          ]) {
            liquidAlphas[key] = _fresnelTintOf(tester, key).a;
          }
        },
      );

      await _runWithScanner(
        tester,
        fakePlatform: _FakeMobileScannerPlatform(torchState: TorchState.on),
        tier: GrassBagGlassTier.frosted,
        body: (f) async {
          f.emitBarcode('https://example.com/not-a-pair');
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          final scope = tester.widget<GrassBagGlassTierScope>(
            find.ancestor(
              of: find.byType(Scaffold),
              matching: find.byType(GrassBagGlassTierScope),
            ).first,
          );
          expect(scope.tier, equals(GrassBagGlassTier.frosted));

          for (final key in const [
            'qr-scanner-back-backdrop',
            'qr-scanner-title-backdrop',
            'qr-scanner-torch-backdrop',
            'qr-scanner-hint-backdrop',
            'qr-scanner-dock-backdrop',
          ]) {
            _expectClampBlur(tester, key, 22.0);
          }

          for (final key in const [
            'qr-scanner-title-pill',
            'qr-scanner-hint-pill',
            'qr-scanner-action-dock',
          ]) {
            expect(
              _fresnelTintOf(tester, key).a,
              greaterThan(liquidAlphas[key]! + 0.15),
              reason: 'Frosted $key must be noticeably denser than Liquid',
            );
          }

          // Active torch retains semantic darkTokens.warn tint.
          final darkTokens = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
          final torchBtn = tester.widget<GrassBagGlassCircleButton>(
            find.byKey(const ValueKey('qr-scanner-torch-btn')),
          );
          expect(torchBtn.tintColor, equals(darkTokens.warn.withValues(alpha: 0.22)));
        },
      );
    });

    for (final mode in const [
      (label: 'Solid tier', tier: GrassBagGlassTier.solid, hc: false, rt: false, minAlpha: 0.92, minBorderAlpha: 0.35),
      (label: 'High Contrast', tier: GrassBagGlassTier.liquid, hc: true, rt: false, minAlpha: 0.95, minBorderAlpha: 0.55),
      (label: 'Reduce Transparency', tier: GrassBagGlassTier.liquid, hc: false, rt: true, minAlpha: 0.92, minBorderAlpha: 0.35),
    ]) {
      testWidgets('${mode.label} disables BackdropFilter, uses 0.92~0.96 solid fill, 1.0px light border, and zero shadows', (tester) async {
        await _runWithScanner(
          tester,
          fakePlatform: _FakeMobileScannerPlatform(torchState: TorchState.on),
          tier: mode.tier,
          highContrast: mode.hc,
          reduceTransparency: mode.rt,
          body: (f) async {
            f.emitBarcode('https://example.com/not-a-pair');
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));

            final scope = tester.widget<GrassBagGlassTierScope>(
              find.ancestor(
                of: find.byType(Scaffold),
                matching: find.byType(GrassBagGlassTierScope),
              ).first,
            );
            expect(scope.tier, equals(GrassBagGlassTier.solid));
            expect(find.byType(BackdropFilter), findsNothing);

            for (final key in const [
              'qr-scanner-back-btn',
              'qr-scanner-title-pill',
              'qr-scanner-torch-btn',
              'qr-scanner-hint-pill',
              'qr-scanner-action-dock',
            ]) {
              final dec = _solidDecorationOf(tester, key);
              expect(dec.shadows, isNull, reason: '$key must have zero dirty shadows');
              expect(dec.color!.a, greaterThanOrEqualTo(mode.minAlpha));
              expect(dec.color!.a, lessThanOrEqualTo(0.961));
              final side = switch (dec.shape) {
                CircleBorder s => s.side,
                StadiumBorder s => s.side,
                RoundedSuperellipseBorder s => s.side,
                _ => fail('Unexpected shape ${dec.shape} for $key'),
              };
              expect(side.width, closeTo(1.0, 0.001));
              expect(side.color.a, greaterThanOrEqualTo(mode.minBorderAlpha));
            }
          },
        );
      });
    }

    testWidgets('Camera error card uses ClipRSuperellipse + clamp BackdropFilter on glass tiers and 1.0px bordered solid on HC', (tester) async {
      // Liquid error card
      await _runWithScanner(
        tester,
        fakePlatform: _FakeMobileScannerPlatform(
          simulateError: const MobileScannerException(
            errorCode: MobileScannerErrorCode.permissionDenied,
          ),
        ),
        tier: GrassBagGlassTier.liquid,
        body: (_) async {
          expect(find.text('未获得相机权限'), findsOneWidget);
          _expectClampBlur(tester, 'qr-scanner-error-backdrop', 18.0);
          expect(
            find.ancestor(
              of: find.byKey(const ValueKey('qr-scanner-error-backdrop')),
              matching: find.byType(ClipRSuperellipse),
            ),
            findsOneWidget,
          );
          final errSurf = tester.widget<GrassBagFresnelGlassSurface>(
            find.byKey(const ValueKey('qr-scanner-error-card')),
          );
          expect(errSurf.elevated, isFalse);
          expect(errSurf.paintTopSheen, isFalse);
        },
      );

      // Frosted error card
      await _runWithScanner(
        tester,
        fakePlatform: _FakeMobileScannerPlatform(
          simulateError: const MobileScannerException(
            errorCode: MobileScannerErrorCode.permissionDenied,
          ),
        ),
        tier: GrassBagGlassTier.frosted,
        body: (_) async {
          _expectClampBlur(tester, 'qr-scanner-error-backdrop', 22.0);
          expect(_fresnelTintOf(tester, 'qr-scanner-error-card').a, greaterThanOrEqualTo(0.60));
        },
      );

      // High Contrast error card
      await _runWithScanner(
        tester,
        fakePlatform: _FakeMobileScannerPlatform(
          simulateError: const MobileScannerException(
            errorCode: MobileScannerErrorCode.permissionDenied,
          ),
        ),
        tier: GrassBagGlassTier.liquid,
        highContrast: true,
        body: (_) async {
          expect(find.byType(BackdropFilter), findsNothing);
          final dec = _solidDecorationOf(tester, 'qr-scanner-error-card');
          expect(dec.shadows, isNull);
          expect(dec.color!.a, closeTo(0.96, 0.001));
          final side = (dec.shape as RoundedSuperellipseBorder).side;
          expect(side.width, closeTo(1.0, 0.001));
          expect(side.color.a, greaterThanOrEqualTo(0.55));
        },
      );
    });
  });

  if (_captureStage.isNotEmpty && _captureOutDir.isNotEmpty) {
    final specs = [
      (name: 'liquid', tier: GrassBagGlassTier.liquid, hc: false),
      (name: 'frosted', tier: GrassBagGlassTier.frosted, hc: false),
      (name: 'high_contrast', tier: GrassBagGlassTier.liquid, hc: true),
    ];

    for (final spec in specs) {
      testWidgets('capture $_captureStage viewfinder ${spec.name}', (tester) async {
        final key = GlobalKey();
        await _runWithScanner(
          tester,
          fakePlatform: _FakeMobileScannerPlatform(torchState: TorchState.on),
          tier: spec.tier,
          captureKey: key,
          highContrast: spec.hc,
          body: (f) async {
            f.emitBarcode('https://example.com/not-a-pair-qr');
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));
            await _saveRepaintPng(
              tester,
              key,
              '$_captureOutDir/${_captureStage}_viewfinder_${spec.name}.png',
            );
          },
        );
      });

      testWidgets('capture $_captureStage error ${spec.name}', (tester) async {
        final key = GlobalKey();
        await _runWithScanner(
          tester,
          fakePlatform: _FakeMobileScannerPlatform(
            simulateError: const MobileScannerException(
              errorCode: MobileScannerErrorCode.permissionDenied,
            ),
          ),
          tier: spec.tier,
          captureKey: key,
          highContrast: spec.hc,
          body: (f) async {
            f.emitBarcode('https://example.com/not-a-pair-qr');
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));
            await _saveRepaintPng(
              tester,
              key,
              '$_captureOutDir/${_captureStage}_error_${spec.name}.png',
            );
          },
        );
      });
    }
  }
}
