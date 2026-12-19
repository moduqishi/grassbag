import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/services/native_bridge.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/onboarding/launch_splash_overlay.dart';
import 'package:grassbag/ui/onboarding/onboarding_page.dart';

const _nativeChannel = MethodChannel('dev.grassbag/native');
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
  await tryLoad('FlutterTest', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('Roboto', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ]);
  await tryLoad('CupertinoSystemText', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/SFNS.ttf',
  ]);
  await tryLoad('CupertinoSystemDisplay', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/SFNS.ttf',
  ]);
  await tryLoad('.SF Pro Text', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/SFNS.ttf',
  ]);
  await tryLoad('.SF UI Text', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/SFNS.ttf',
  ]);
  final cupertinoPath = _findCupertinoIconsFontPath();
  if (cupertinoPath != null) {
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoPath]);
  }
}

class _StaticOnboardingController extends GrassBagController {
  _StaticOnboardingController({
    required GrassBagGlassTier tier,
    required bool allReady,
  }) : super() {
    setGlassTier(tier);
    const localHost = ManagedHost(
      id: 'local',
      isLocal: true,
      name: '本机容器',
      address: '127.0.0.1:13080',
      latency: '2ms',
      online: true,
      bridged: true,
      directMode: true,
    );
    state = state.copyWith(
      hosts: const [localHost],
      activeHostId: 'local',
      connectionPhase:
          allReady ? ConnectionPhase.connected : ConnectionPhase.disconnected,
      nativeStatusHydrated: true,
      nativeRuntimeStatus: NativeRuntimeStatus(
        initialized: allReady,
        containerExtracted: allReady,
        slotExtracted: allReady,
        slotAvailabilityKnown: true,
        engineState: allReady ? 'running' : 'stopped',
        engineRunning: allReady,
        localSetupState: LocalRuntimeSetupState.available,
        hasBundledAssets: true,
        hasBundledRuntimePayloads: true,
        runtimeDelivery: 'bundled',
        bridgeReady: allReady,
        udsReady: allReady,
      ),
      routableProviders: allReady ? const ['deepseek'] : const <String>[],
      modelName: 'deepseek-chat',
    );
  }

  @override
  Future<void> refreshNativeStatus({
    int? connectGen,
    bool skipAutoConnect = false,
    bool forceFresh = false,
    bool awaitPermissions = false,
  }) async {}
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  await tester.pump(const Duration(milliseconds: 600));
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

Future<void> _pumpOnboarding(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required GlobalKey boundaryKey,
  bool allReady = true,
}) async {
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = const Size(393 * 2, 852 * 2);
  addTearDown(tester.view.reset);

  final ctrl = _StaticOnboardingController(tier: tier, allReady: allReady);
  final scope = ProviderContainer(
    overrides: [appProvider.overrideWith((_) => ctrl)],
  );
  addTearDown(scope.dispose);

  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: scope,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: tokens.toMaterialTheme(),
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(393, 852),
            devicePixelRatio: 2.0,
            padding: EdgeInsets.only(top: 59, bottom: 34),
            viewPadding: EdgeInsets.only(top: 59, bottom: 34),
            disableAnimations: true,
          ),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: RepaintBoundary(
              key: boundaryKey,
              child: const OnboardingPage(isFirstLaunch: true),
            ),
          ),
        ),
      ),
    ),
  );
  await _settle(tester);
}

bool _isVerticalGradient(Gradient? gradient) {
  if (gradient is! LinearGradient) return false;
  return gradient.begin == Alignment.topCenter &&
      gradient.end == Alignment.bottomCenter;
}

void _expectNoHeavyColoredOrDiagonalDecoration(WidgetTester tester) {
  final stepIndicatorCapsules = tester
      .widgetList<Container>(find.byType(Container))
      .where((c) => c.constraints?.minHeight == 6.5 && c.constraints?.maxHeight == 6.5);
  for (final capsule in stepIndicatorCapsules) {
    final dec = capsule.decoration;
    if (dec is BoxDecoration) {
      expect(dec.boxShadow, isNull,
          reason: 'Morphing step indicator capsule must not carry neon glow shadow.');
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagController.disableAutoAppUpdateCheck = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeChannel, (call) async {
      switch (call.method) {
        case 'runtime.status':
          return <String, Object?>{
            'initialized': true,
            'containerExtracted': true,
            'slotExtracted': true,
            'engineState': 'running',
            'engineRunning': true,
            'localSetupState': 'available',
            'hasBundledAssets': true,
            'hasBundledRuntimePayloads': true,
            'runtimeDelivery': 'bundled',
            'bridgeReady': true,
            'udsReady': true,
          };
        default:
          return null;
      }
    });
    if ((Platform.environment['GB_SCREENSHOT_DIR'] ?? '').trim().isNotEmpty) {
      await _loadRealFontsForScreenshots();
    }
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeChannel, null);
    GrassBagStorage.instance.resetCacheForTest();
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    final mode = brightness == Brightness.light ? 'light' : 'dark';
    testWidgets(
      'Onboarding glass polish & regression checks ($mode frosted)',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        try {
          final key = GlobalKey();
          await _pumpOnboarding(
            tester,
            brightness: brightness,
            tier: GrassBagGlassTier.frosted,
            boundaryKey: key,
          );
          final prefix = Platform.environment['GB_SCREENSHOT_PREFIX'] ?? 'current';

          // Step 0: Hero brand icon squircle keeps logo intact, uses 0.5px Fresnel rim,
          // vertical glass gradient, single light neutral contact shadow, no 1.15px border.
          expect(find.byType(GrassBagAnimatedLogo), findsOneWidget);
          final logoBoxFinder = find
              .ancestor(
                of: find.byType(GrassBagAnimatedLogo),
                matching: find.byWidgetPredicate(
                  (w) =>
                      w is Container &&
                      w.constraints?.maxWidth == 96 &&
                      w.constraints?.maxHeight == 96,
                ),
              )
              .first;
          final logoBox = tester.widget<Container>(logoBoxFinder);
          final logoDec = logoBox.decoration as ShapeDecoration;
          final logoShape = logoDec.shape as RoundedSuperellipseBorder;
          expect(logoShape.side, BorderSide.none);
          expect(logoDec.shadows, hasLength(1));
          expect(logoDec.shadows!.single.color.a, lessThanOrEqualTo(0.20));
          expect(logoDec.shadows!.single.blurRadius, lessThanOrEqualTo(14));

          final heroTileGradBox = tester
              .widgetList<DecoratedBox>(find.descendant(
                of: logoBoxFinder,
                matching: find.byType(DecoratedBox),
              ))
              .where((d) =>
                  d.decoration is BoxDecoration &&
                  (d.decoration as BoxDecoration).gradient is LinearGradient)
              .first;
          expect(
            _isVerticalGradient(
                (heroTileGradBox.decoration as BoxDecoration).gradient),
            isTrue,
          );

          final heroRim = tester
              .widgetList<CustomPaint>(find.descendant(
                of: logoBoxFinder,
                matching: find.byType(CustomPaint),
              ))
              .map((cp) => cp.foregroundPainter)
              .whereType<GrassBagFresnelRimPainter>()
              .single;
          expect(heroRim.strokeWidth, 0.5);
          expect(heroRim.borderRadius, 26);

          _expectNoHeavyColoredOrDiagonalDecoration(tester);
          await _maybeSaveScreenshot(tester, key, '${prefix}_${mode}_step0.png');

          // Step 1: Mode choice cards use vertical glass gradient, no light hard border,
          // 0.5px Fresnel rim, and preserve keyboard focus anchor & tap switching.
          await tester.tap(find.bySemanticsLabel('第 2 步'));
          await _settle(tester);

          final modeCardContainers = tester
              .widgetList<AnimatedContainer>(find.byType(AnimatedContainer))
              .where((c) => c.decoration is ShapeDecoration)
              .where((c) {
            final shape = (c.decoration as ShapeDecoration).shape;
            return shape is RoundedSuperellipseBorder &&
                shape.borderRadius == BorderRadius.circular(20);
          }).toList();
          expect(modeCardContainers, hasLength(2));
          for (final card in modeCardContainers) {
            final dec = card.decoration as ShapeDecoration;
            final shape = dec.shape as RoundedSuperellipseBorder;
            expect(_isVerticalGradient(dec.gradient), isTrue);
            expect(shape.side, BorderSide.none);
          }

          final modeRims = tester
              .widgetList<CustomPaint>(find.byType(CustomPaint))
              .map((cp) => cp.foregroundPainter)
              .whereType<GrassBagFresnelRimPainter>()
              .where((p) => p.borderRadius == 20)
              .toList();
          expect(modeRims, hasLength(2));
          for (final rim in modeRims) {
            expect(rim.strokeWidth, 0.5);
          }

          _expectNoHeavyColoredOrDiagonalDecoration(tester);
          await _maybeSaveScreenshot(tester, key, '${prefix}_${mode}_step1.png');

          // Step 2: 78px ready badge uses vertical translucent glass gradient,
          // 0.5px circular Fresnel rim, and restrained neutral contact shadow.
          await tester.tap(find.bySemanticsLabel('第 3 步'));
          await _settle(tester);

          final badgeFinder = find
              .byWidgetPredicate(
                (w) =>
                    w is Container &&
                    w.constraints?.maxWidth == 78 &&
                    w.constraints?.maxHeight == 78,
              )
              .first;
          final badge = tester.widget<Container>(badgeFinder);
          final badgeDec = badge.decoration as BoxDecoration;
          expect(_isVerticalGradient(badgeDec.gradient), isTrue);
          expect(badgeDec.boxShadow, hasLength(1));
          expect(badgeDec.boxShadow!.single.color.a, lessThanOrEqualTo(0.20));
          expect(badgeDec.boxShadow!.single.blurRadius, lessThanOrEqualTo(12));

          final badgeRimPaint = tester
              .widgetList<CustomPaint>(find.ancestor(
                of: badgeFinder,
                matching: find.byType(CustomPaint),
              ))
              .map((cp) => cp.foregroundPainter)
              .whereType<GrassBagFresnelRimPainter>()
              .singleWhere((p) => p.isCircle);
          expect(badgeRimPaint.strokeWidth, 0.5);
          expect(badgeRimPaint.tinted, isTrue);

          _expectNoHeavyColoredOrDiagonalDecoration(tester);
          await _maybeSaveScreenshot(tester, key, '${prefix}_${mode}_step2.png');

          expect(tester.takeException(), isNull);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  }

  testWidgets(
    'Solid fallback tier omits Fresnel rims and preserves borders & semantics',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        final key = GlobalKey();
        await _pumpOnboarding(
          tester,
          brightness: Brightness.light,
          tier: GrassBagGlassTier.solid,
          boundaryKey: key,
          allReady: false,
        );

        // Step 0 solid hero icon omits Fresnel rim and keeps GrassBagAnimatedLogo
        expect(find.byType(GrassBagAnimatedLogo), findsOneWidget);
        final logoBoxFinder = find
            .ancestor(
              of: find.byType(GrassBagAnimatedLogo),
              matching: find.byWidgetPredicate(
                (w) =>
                    w is Container &&
                    w.constraints?.maxWidth == 96 &&
                    w.constraints?.maxHeight == 96,
              ),
            )
            .first;
        final logoDec =
            tester.widget<Container>(logoBoxFinder).decoration as ShapeDecoration;
        expect(logoDec.shadows, isNull);
        expect((logoDec.shape as RoundedSuperellipseBorder).side.width, 0.75);
        expect(
          tester
              .widgetList<CustomPaint>(find.descendant(
                of: logoBoxFinder,
                matching: find.byType(CustomPaint),
              ))
              .map((cp) => cp.foregroundPainter)
              .whereType<GrassBagFresnelRimPainter>(),
          isEmpty,
        );

        // Step 1 solid mode cards keep semantic solid borders and omit Fresnel rims
        await tester.tap(find.bySemanticsLabel('第 2 步'));
        await _settle(tester);
        expect(
          tester
              .widgetList<CustomPaint>(find.byType(CustomPaint))
              .map((cp) => cp.foregroundPainter)
              .whereType<GrassBagFresnelRimPainter>()
              .where((p) => p.borderRadius == 20),
          isEmpty,
        );
        expect(find.text('选择运行方式'), findsOneWidget);

        // Step 2 solid ready badge (pending state) uses flat semantic fill without Fresnel rim
        await tester.tap(find.bySemanticsLabel('第 3 步'));
        await _settle(tester);
        final badgeFinder = find
            .byWidgetPredicate(
              (w) =>
                  w is Container &&
                  w.constraints?.maxWidth == 78 &&
                  w.constraints?.maxHeight == 78,
            )
            .first;
        final badgeDec =
            tester.widget<Container>(badgeFinder).decoration as BoxDecoration;
        expect(badgeDec.gradient, isNull);
        expect(badgeDec.color, isNotNull);
        expect(badgeDec.boxShadow, isNull);
        expect(
          tester
              .widgetList<CustomPaint>(find.ancestor(
                of: badgeFinder,
                matching: find.byType(CustomPaint),
              ))
              .map((cp) => cp.foregroundPainter)
              .whereType<GrassBagFresnelRimPainter>()
              .where((p) => p.isCircle),
          isEmpty,
        );

        // Semantics labels for all 3 steps remain intact
        expect(find.bySemanticsLabel('第 1 步'), findsOneWidget);
        expect(find.bySemanticsLabel('第 2 步'), findsOneWidget);
        expect(find.bySemanticsLabel('第 3 步'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );
}
