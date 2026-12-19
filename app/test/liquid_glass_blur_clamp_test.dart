import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart' show Capabilities;
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/composer_queue.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

void _configurePhoneViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.viewInsets = FakeViewPadding.zero;
  addTearDown(tester.view.reset);
}

GrassBagAppState _seedState(
  GrassBagAppState base, {
  required GrassBagGlassTier glassTier,
  List<QueuedMessageItem> queuedMessages = const [],
  bool isStreaming = false,
}) {
  final now = DateTime(2026, 12, 19, 11, 20).millisecondsSinceEpoch;
  const host = ManagedHost(
    id: 'host-test',
    isLocal: false,
    name: 'Mac Studio',
    address: 'https://mac-studio.local:8767',
    latency: '12ms',
    online: true,
    bridged: true,
    token: 'test-token',
  );
  const ws = WorkspaceItem(
    id: 'ws-main',
    name: 'grassbag',
    path: '/Users/dev/grassbag',
    branch: 'main',
    explicit: true,
    sessionCount: 2,
  );
  return base.copyWith(
    onboardingCompleted: true,
    glassTier: glassTier,
    activeHostId: host.id,
    hosts: [base.localHost, host],
    connectionPhase: ConnectionPhase.connected,
    hydratingDomains: false,
    loadingSessions: false,
    workspaces: const [ws],
    activeWorkspace: ws.id,
    activeSessionId: 'sess-1',
    isStreaming: isStreaming,
    liveCapabilities: Capabilities.fromJson({
      'v': 1,
      'bootId': 'boot-blur-clamp',
      'domains': {
        'chat': {
          'ok': true,
          'features': ['queue', 'steer', 'queue-next-v1'],
        },
      },
    }),
    sessions: [
      ChatSessionItem(
        id: 'sess-1',
        title: '液态玻璃 BackdropFilter 边缘裁剪验证',
        group: '今天',
        workspaceId: ws.id,
        workspaceName: ws.name,
        cwd: ws.path,
        updatedAt: now - 60000,
        pinned: true,
      ),
    ],
    queuedMessages: queuedMessages,
  );
}

Widget _wrapHarness({
  required ProviderContainer container,
  required Widget home,
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
  bool reduceTransparency = false,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: tokens.toMaterialTheme(),
      builder: (context, child) {
        final media = MediaQuery.of(context);
        return MediaQuery(
          data: media.copyWith(highContrast: highContrast),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: GlassAccessibilityScope(
              reduceTransparency: reduceTransparency,
              child: child ?? const SizedBox.shrink(),
            ),
          ),
        );
      },
      home: home,
    ),
  );
}

void _expectClampedBlur(ui.ImageFilter? filter, double sigma) {
  expect(filter, isNotNull);
  expect(
    filter,
    equals(
      ui.ImageFilter.blur(
        sigmaX: sigma,
        sigmaY: sigma,
        tileMode: ui.TileMode.clamp,
      ),
    ),
  );
  expect(
    filter,
    isNot(equals(ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma))),
  );
  expect(
    filter,
    isNot(
      equals(
        ui.ImageFilter.blur(
          sigmaX: sigma,
          sigmaY: sigma,
          tileMode: ui.TileMode.decal,
        ),
      ),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const sampleQueued = [
    QueuedMessageItem(
      id: 'q1',
      text: '第一条排队消息',
      mode: 'queue',
    ),
    QueuedMessageItem(
      id: 'q2',
      text: '第二条排队消息',
      mode: 'queue',
    ),
  ];

  setUpAll(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
    GrassBagGlassConfig.supportsNativeShaderBackdropOverrideForTesting = false;
    GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = false;
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  tearDown(() {
    GrassBagGlassConfig.supportsNativeShaderBackdropOverrideForTesting = null;
    GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null;
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  group('GrassBagShell top bar & ComposerBar BackdropFilter TileMode.clamp', () {
    for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
      final composerSigma = tier == GrassBagGlassTier.liquid ? 14.0 : 12.0;

      testWidgets('enables TileMode.clamp in ${tier.name} tier', (tester) async {
        _configurePhoneViewport(tester);
        final container = ProviderContainer();
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = _seedState(container.read(appProvider), glassTier: tier);

        await tester.pumpWidget(
          _wrapHarness(
            container: container,
            brightness: Brightness.dark,
            tier: tier,
            home: const GrassBagShell(),
          ),
        );
        await tester.pump(const Duration(milliseconds: 400));

        final allFilters = tester
            .widgetList<BackdropFilter>(find.byType(BackdropFilter))
            .toList();
        expect(allFilters.length, greaterThanOrEqualTo(2));
        for (final bf in allFilters) {
          expect(bf.filter.toString(), contains('clamp'));
        }

        // Composer pill specifically uses 14.0 (liquid) or 12.0 (frosted)
        final composerBackdrop = tester.widget<BackdropFilter>(
          find
              .ancestor(
                of: find.byKey(const ValueKey('composer-pill')),
                matching: find.byType(BackdropFilter),
              )
              .first,
        );
        _expectClampedBlur(composerBackdrop.filter, composerSigma);

        // At least one top floating glass lens BackdropFilter uses sigma 14.0 clamp
        final topLensFilters = allFilters.where(
          (bf) =>
              bf.filter ==
              ui.ImageFilter.blur(
                sigmaX: 14.0,
                sigmaY: 14.0,
                tileMode: ui.TileMode.clamp,
              ),
        );
        expect(topLensFilters, isNotEmpty);

        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(seconds: 2));
      });
    }

    for (final mode in [
      (label: 'solid tier', tier: GrassBagGlassTier.solid, hc: false, rt: false),
      (label: 'high contrast', tier: GrassBagGlassTier.liquid, hc: true, rt: false),
      (label: 'reduce transparency', tier: GrassBagGlassTier.liquid, hc: false, rt: true),
    ]) {
      testWidgets('omits BackdropFilter under ${mode.label}', (tester) async {
        _configurePhoneViewport(tester);
        final container = ProviderContainer();
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = _seedState(container.read(appProvider), glassTier: mode.tier);

        await tester.pumpWidget(
          _wrapHarness(
            container: container,
            brightness: Brightness.light,
            tier: mode.tier,
            highContrast: mode.hc,
            reduceTransparency: mode.rt,
            home: const GrassBagShell(),
          ),
        );
        await tester.pump(const Duration(milliseconds: 400));

        expect(find.byType(BackdropFilter), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(seconds: 2));
      });
    }
  });

  group('ComposerQueueDeck pill & card BackdropFilter TileMode.clamp', () {
    for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
      for (final expanded in [false, true]) {
        final shapeLabel = expanded ? 'card (isPill: false)' : 'pill (isPill: true)';
        testWidgets('$shapeLabel uses TileMode.clamp in ${tier.name} tier',
            (tester) async {
          if (!expanded) {
            debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
          }
          try {
            _configurePhoneViewport(tester);
            final container = ProviderContainer();
            final ctrl = container.read(appProvider.notifier);
            ctrl.state = _seedState(
              container.read(appProvider),
              glassTier: tier,
              queuedMessages: sampleQueued,
              isStreaming: true,
            );

            await tester.pumpWidget(
              _wrapHarness(
                container: container,
                brightness: Brightness.dark,
                tier: tier,
                home: Scaffold(
                  body: Center(
                    child: SizedBox(
                      width: 360,
                      child: ComposerQueueDeck(
                        queuedMessages: sampleQueued,
                        lastRemovedItem: null,
                        isStreaming: true,
                        tier: tier,
                        onBeforeRecall: () {},
                        initialExpanded: expanded,
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump(const Duration(milliseconds: 300));

            final bfFinder = find.byType(BackdropFilter);
            expect(bfFinder, findsOneWidget);
            final bf = tester.widget<BackdropFilter>(bfFinder);
            _expectClampedBlur(bf.filter, 20.0);

            if (expanded) {
              expect(
                find.ancestor(
                  of: bfFinder,
                  matching: find.byType(ClipRSuperellipse),
                ),
                findsOneWidget,
              );
            } else {
              expect(
                find.ancestor(
                  of: bfFinder,
                  matching: find.byType(ClipRRect),
                ),
                findsOneWidget,
              );
            }

            await tester.pumpWidget(const SizedBox.shrink());
            container.dispose();
            await tester.pump(const Duration(milliseconds: 100));
          } finally {
            debugDefaultTargetPlatformOverride = null;
          }
        });
      }
    }

    for (final mode in [
      (label: 'solid tier', tier: GrassBagGlassTier.solid, hc: false, rt: false),
      (label: 'high contrast', tier: GrassBagGlassTier.liquid, hc: true, rt: false),
      (label: 'reduce transparency', tier: GrassBagGlassTier.liquid, hc: false, rt: true),
    ]) {
      testWidgets('omits BackdropFilter under ${mode.label} (pill & card)',
          (tester) async {
        _configurePhoneViewport(tester);
        final container = ProviderContainer();
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = _seedState(
          container.read(appProvider),
          glassTier: mode.tier,
          queuedMessages: sampleQueued,
          isStreaming: true,
        );

        await tester.pumpWidget(
          _wrapHarness(
            container: container,
            brightness: Brightness.light,
            tier: mode.tier,
            highContrast: mode.hc,
            reduceTransparency: mode.rt,
            home: Scaffold(
              body: Column(
                children: [
                  ComposerQueueDeck(
                    queuedMessages: sampleQueued,
                    lastRemovedItem: null,
                    isStreaming: true,
                    tier: mode.tier,
                    onBeforeRecall: () {},
                    initialExpanded: false,
                  ),
                  ComposerQueueDeck(
                    queuedMessages: sampleQueued,
                    lastRemovedItem: null,
                    isStreaming: true,
                    tier: mode.tier,
                    onBeforeRecall: () {},
                    initialExpanded: true,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.byType(BackdropFilter), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(milliseconds: 100));
      });
    }
  });

  group('SessionsSidebar phone drawer BackdropFilter TileMode.clamp', () {
    for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
      testWidgets('enables TileMode.clamp in ${tier.name} tier', (tester) async {
        _configurePhoneViewport(tester);
        final container = ProviderContainer();
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = _seedState(container.read(appProvider), glassTier: tier);

        await tester.pumpWidget(
          _wrapHarness(
            container: container,
            brightness: Brightness.dark,
            tier: tier,
            home: Scaffold(
              body: SizedBox(
                width: 320,
                height: 844,
                child: SessionsSidebar(
                  isTabletDocked: false,
                  onOpenTerminal: () {},
                  onOpenFeatures: () {},
                  onOpenSettings: () {},
                  onOpenHostsSettings: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        final bfFinder = find.byType(BackdropFilter);
        expect(bfFinder, findsOneWidget);
        final bf = tester.widget<BackdropFilter>(bfFinder);
        _expectClampedBlur(bf.filter, 16.0);

        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(milliseconds: 100));
      });
    }

    for (final mode in [
      (label: 'solid tier', tier: GrassBagGlassTier.solid, hc: false, rt: false),
      (label: 'high contrast', tier: GrassBagGlassTier.liquid, hc: true, rt: false),
      (label: 'reduce transparency', tier: GrassBagGlassTier.liquid, hc: false, rt: true),
    ]) {
      testWidgets('omits BackdropFilter under ${mode.label}', (tester) async {
        _configurePhoneViewport(tester);
        final container = ProviderContainer();
        final ctrl = container.read(appProvider.notifier);
        ctrl.state = _seedState(container.read(appProvider), glassTier: mode.tier);

        await tester.pumpWidget(
          _wrapHarness(
            container: container,
            brightness: Brightness.light,
            tier: mode.tier,
            highContrast: mode.hc,
            reduceTransparency: mode.rt,
            home: Scaffold(
              body: SizedBox(
                width: 320,
                height: 844,
                child: SessionsSidebar(
                  isTabletDocked: false,
                  onOpenTerminal: () {},
                  onOpenFeatures: () {},
                  onOpenSettings: () {},
                  onOpenHostsSettings: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.byType(BackdropFilter), findsNothing);

        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(milliseconds: 100));
      });
    }
  });
}
