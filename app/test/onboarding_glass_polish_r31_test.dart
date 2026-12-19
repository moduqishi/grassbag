import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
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

class _R31OnboardingController extends GrassBagController {
  _R31OnboardingController({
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

Future<void> _pumpOnboarding(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool allReady = true,
  bool highContrast = false,
  bool disableAnimations = true,
  Size logicalSize = const Size(393, 852),
  bool wrapWithTierScope = true,
}) async {
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize =
      Size(logicalSize.width * 2, logicalSize.height * 2);
  addTearDown(tester.view.reset);

  final ctrl = _R31OnboardingController(tier: tier, allReady: allReady);
  final scope = ProviderContainer(
    overrides: [appProvider.overrideWith((_) => ctrl)],
  );
  addTearDown(scope.dispose);

  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final Widget page = wrapWithTierScope
      ? GrassBagGlassTierScope(
          tier: tier,
          child: const OnboardingPage(isFirstLaunch: true),
        )
      : const OnboardingPage(isFirstLaunch: true);

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: scope,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: tokens.toMaterialTheme(),
        home: MediaQuery(
          data: MediaQueryData(
            size: logicalSize,
            devicePixelRatio: 2.0,
            padding: const EdgeInsets.only(top: 59, bottom: 34),
            viewPadding: const EdgeInsets.only(top: 59, bottom: 34),
            disableAnimations: disableAnimations,
            highContrast: highContrast,
          ),
          child: page,
        ),
      ),
    ),
  );
  await _settle(tester);
}

Finder _logoContainerFinder() => find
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

Finder _readyBadgeFinder() => find
    .byWidgetPredicate(
      (w) =>
          w is Container &&
          w.constraints?.maxWidth == 78 &&
          w.constraints?.maxHeight == 78,
    )
    .first;

List<AnimatedContainer> _modeCardContainers(WidgetTester tester) => tester
    .widgetList<AnimatedContainer>(find.byType(AnimatedContainer))
    .where((c) => c.decoration is ShapeDecoration)
    .where((c) {
      final shape = (c.decoration as ShapeDecoration).shape;
      return shape is RoundedSuperellipseBorder &&
          shape.borderRadius == BorderRadius.circular(20);
    }).toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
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
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_nativeChannel, null);
    GrassBagStorage.instance.resetCacheForTest();
  });

  for (final brightness in [Brightness.light, Brightness.dark]) {
    final mode = brightness == Brightness.light ? 'light' : 'dark';

    testWidgets(
      'R31 3-tier differentiation (liquid/frosted/solid) across all 3 steps ($mode)',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        try {
          final heroAlphas = <GrassBagGlassTier, double>{};
          final badgeAlphas = <GrassBagGlassTier, double>{};
          final selectedCardAlphas = <GrassBagGlassTier, double>{};

          for (final tier in GrassBagGlassTier.values) {
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump();
            await _pumpOnboarding(
              tester,
              brightness: brightness,
              tier: tier,
              allReady: true,
              disableAnimations: false,
            );

            final isSolid = tier == GrassBagGlassTier.solid;
            final isLiquid = tier == GrassBagGlassTier.liquid;
            final isFrosted = tier == GrassBagGlassTier.frosted;

            // --- Step 0: Hero Logo Tile ---
            expect(find.byType(GrassBagAnimatedLogo), findsOneWidget);
            final logoDec = tester
                .widget<Container>(_logoContainerFinder())
                .decoration as ShapeDecoration;
            expect(logoDec.shadows, isNull,
                reason: 'Logo tile must omit heavy BoxShadow ($mode/$tier)');
            expect(
              (logoDec.shape as RoundedSuperellipseBorder).side,
              BorderSide.none,
              reason:
                  'Logo tile must stay borderless outside highContrast ($mode/$tier)',
            );

            final heroSurface = tester.widget<DecoratedBox>(
              find.byKey(const ValueKey('onboarding-hero-tile-surface')),
            );
            final heroSurfaceDec = heroSurface.decoration as BoxDecoration;
            expect(heroSurfaceDec.gradient, isNull,
                reason: 'Logo tile must not use hand-written LinearGradient ($mode/$tier)');
            expect(heroSurfaceDec.color, isNotNull);
            heroAlphas[tier] = heroSurfaceDec.color!.a;

            final heroRims = tester
                .widgetList<CustomPaint>(find.descendant(
                  of: _logoContainerFinder(),
                  matching: find.byType(CustomPaint),
                ))
                .map((cp) => cp.foregroundPainter)
                .whereType<GrassBagFresnelRimPainter>()
                .toList();
            if (isSolid) {
              expect(heroRims, isEmpty);
            } else {
              expect(heroRims, hasLength(1));
              final rim = heroRims.single;
              expect(rim.borderRadius, 26);
              expect(rim.frosted, isFrosted);
              expect(rim.paintTopSheen, isLiquid);
              expect(rim.strokeWidth, isLiquid ? 0.65 : 0.55);
            }

            // --- Step 1: Mode Choice Cards ---
            await tester.tap(find.bySemanticsLabel('第 2 步'));
            await _settle(tester);

            final cards = _modeCardContainers(tester);
            expect(cards, hasLength(2));
            for (final c in cards) {
              final dec = c.decoration as ShapeDecoration;
              expect(dec.gradient, isNull,
                  reason: '_ModeChoiceCard must not use hand-written LinearGradient ($mode/$tier)');
              expect(dec.color, isNotNull);
              expect(dec.shadows, isNull);
              expect(
                (dec.shape as RoundedSuperellipseBorder).side,
                BorderSide.none,
                reason:
                    '_ModeChoiceCard must stay borderless outside highContrast ($mode/$tier)',
              );
            }
            selectedCardAlphas[tier] =
                (cards.first.decoration as ShapeDecoration).color!.a;

            final cardRims = tester
                .widgetList<CustomPaint>(find.byType(CustomPaint))
                .map((cp) => cp.foregroundPainter)
                .whereType<GrassBagFresnelRimPainter>()
                .where((p) => p.borderRadius == 20)
                .toList();
            if (isSolid) {
              expect(cardRims, isEmpty);
            } else {
              expect(cardRims, hasLength(2));
              final selectedRim = cardRims.firstWhere((r) => r.tinted);
              final idleRim = cardRims.firstWhere((r) => !r.tinted);
              expect(selectedRim.frosted, isFrosted);
              expect(idleRim.frosted, isFrosted);
              expect(selectedRim.paintTopSheen, isLiquid);
              expect(idleRim.paintTopSheen, isFalse);
              expect(selectedRim.strokeWidth, isLiquid ? 0.75 : 0.65);
              expect(idleRim.strokeWidth, isLiquid ? 0.55 : 0.5);
            }

            // Verify card selection still toggles cleanly
            await tester.tap(find.text('连接远程电脑'));
            await _settle(tester);
            if (!isSolid) {
              final toggledRims = tester
                  .widgetList<CustomPaint>(find.byType(CustomPaint))
                  .map((cp) => cp.foregroundPainter)
                  .whereType<GrassBagFresnelRimPainter>()
                  .where((p) => p.borderRadius == 20)
                  .toList();
              expect(toggledRims.where((r) => r.tinted), hasLength(1));
            }

            // --- Step 2: Ready / Celebration Emblem ---
            await tester.tap(find.bySemanticsLabel('第 3 步'));
            await _settle(tester);

            final badgeDec = tester
                .widget<Container>(_readyBadgeFinder())
                .decoration as BoxDecoration;
            expect(badgeDec.gradient, isNull,
                reason: 'Ready badge must not use hand-written LinearGradient ($mode/$tier)');
            expect(badgeDec.boxShadow, isNull,
                reason: 'Ready badge must not use heavy BoxShadow ($mode/$tier)');
            expect(badgeDec.border, isNull,
                reason:
                    'Ready badge must stay borderless outside highContrast ($mode/$tier)');
            expect(badgeDec.color, isNotNull);
            badgeAlphas[tier] = badgeDec.color!.a;

            final badgeRimFinder =
                find.byKey(const ValueKey('onboarding-ready-emblem-rim'));
            if (isSolid) {
              expect(badgeRimFinder, findsNothing);
            } else {
              final rim = tester
                  .widget<CustomPaint>(badgeRimFinder)
                  .foregroundPainter as GrassBagFresnelRimPainter;
              expect(rim.isCircle, isTrue);
              expect(rim.tinted, isTrue);
              expect(rim.frosted, isFrosted);
              expect(rim.paintTopSheen, isLiquid);
              expect(rim.strokeWidth, isLiquid ? 0.65 : 0.55);
            }

            expect(tester.takeException(), isNull);
          }

          // Strict 3-tier translucency progression: liquid < frosted < solid
          expect(heroAlphas[GrassBagGlassTier.liquid]!,
              lessThan(heroAlphas[GrassBagGlassTier.frosted]!));
          expect(heroAlphas[GrassBagGlassTier.frosted]!,
              lessThan(heroAlphas[GrassBagGlassTier.solid]!));
          expect(badgeAlphas[GrassBagGlassTier.liquid]!,
              lessThan(badgeAlphas[GrassBagGlassTier.frosted]!));
          expect(selectedCardAlphas[GrassBagGlassTier.liquid]!,
              lessThan(selectedCardAlphas[GrassBagGlassTier.frosted]!));
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'R31 highContrast renders 1.0px semantic borders and omits Fresnel rims ($mode)',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        try {
          await _pumpOnboarding(
            tester,
            brightness: brightness,
            tier: GrassBagGlassTier.liquid,
            allReady: false,
            highContrast: true,
          );

          // Step 0 Hero Logo Tile
          final logoDec = tester
              .widget<Container>(_logoContainerFinder())
              .decoration as ShapeDecoration;
          final logoSide = (logoDec.shape as RoundedSuperellipseBorder).side;
          expect(logoSide.width, 1.0);
          expect(find.byKey(const ValueKey('onboarding-hero-tile-rim')),
              findsNothing);

          // Step 1 Mode Choice Cards
          await tester.tap(find.bySemanticsLabel('第 2 步'));
          await _settle(tester);
          for (final card in _modeCardContainers(tester)) {
            final side =
                ((card.decoration as ShapeDecoration).shape
                        as RoundedSuperellipseBorder)
                    .side;
            expect(side.width, 1.0);
          }
          expect(
            tester
                .widgetList<CustomPaint>(find.byType(CustomPaint))
                .map((cp) => cp.foregroundPainter)
                .whereType<GrassBagFresnelRimPainter>()
                .where((p) => p.borderRadius == 20),
            isEmpty,
          );

          // Step 2 Ready Emblem (pending state)
          await tester.tap(find.bySemanticsLabel('第 3 步'));
          await _settle(tester);
          final badgeDec = tester
              .widget<Container>(_readyBadgeFinder())
              .decoration as BoxDecoration;
          expect(badgeDec.border, isA<Border>());
          expect((badgeDec.border! as Border).top.width, 1.0);
          expect(find.byKey(const ValueKey('onboarding-ready-emblem-rim')),
              findsNothing);
          expect(tester.takeException(), isNull);
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  }

  testWidgets(
    'R31 ready emblem respects slice.glassTier without GrassBagGlassTierScope',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        await _pumpOnboarding(
          tester,
          brightness: Brightness.dark,
          tier: GrassBagGlassTier.solid,
          wrapWithTierScope: false,
        );
        await tester.tap(find.bySemanticsLabel('第 3 步'));
        await _settle(tester);

        final badgeDec = tester
            .widget<Container>(_readyBadgeFinder())
            .decoration as BoxDecoration;
        expect(badgeDec.border, isNull);
        expect(badgeDec.gradient, isNull);
        expect(badgeDec.boxShadow, isNull);
        expect(find.byKey(const ValueKey('onboarding-ready-emblem-rim')),
            findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'R31 wide Pad viewport renders all 3 onboarding steps cleanly',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        await _pumpOnboarding(
          tester,
          brightness: Brightness.dark,
          tier: GrassBagGlassTier.liquid,
          logicalSize: const Size(1024, 768),
        );
        expect(find.byType(GrassBagAnimatedLogo), findsOneWidget);

        await tester.tap(find.bySemanticsLabel('第 2 步'));
        await _settle(tester);
        expect(_modeCardContainers(tester), hasLength(2));

        await tester.tap(find.bySemanticsLabel('第 3 步'));
        await _settle(tester);
        expect(_readyBadgeFinder(), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  test('R31 ambient painter removes topLeft->bottomRight diagonal LinearGradient',
      () {
    final file = File('lib/ui/onboarding/onboarding_page.dart');
    expect(file.existsSync(), isTrue);
    final src = file.readAsStringSync();
    final painterIdx = src.indexOf('class _OnboardingAmbientPainter');
    expect(painterIdx, greaterThan(0));
    final painterEnd = src.indexOf('class _OnboardingPermissionTile', painterIdx);
    final painterBlock = src.substring(painterIdx, painterEnd);
    expect(painterBlock, isNot(contains('LinearGradient(')));
    expect(painterBlock, isNot(contains('Alignment.topLeft')));
    expect(painterBlock, isNot(contains('Alignment.bottomRight')));
    expect(painterBlock, contains('RadialGradient('));
  });
}
