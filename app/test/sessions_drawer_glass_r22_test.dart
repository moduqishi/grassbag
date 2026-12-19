import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart' show PendingInteraction;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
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

GrassBagAppState _seedDrawerState(
  GrassBagAppState base, {
  required GrassBagGlassTier glassTier,
  ConnectionPhase connectionPhase = ConnectionPhase.connected,
  int pendingInboxCount = 0,
}) {
  final now = DateTime(2026, 12, 19, 18, 15).millisecondsSinceEpoch;
  const host = ManagedHost(
    id: 'host-r22',
    isLocal: false,
    name: 'Mac Studio',
    address: 'https://mac-studio.local:8767',
    latency: '12ms',
    online: true,
    bridged: true,
    token: 'tok-r22',
  );
  const wsMain = WorkspaceItem(
    id: 'ws-main',
    name: 'grassbag',
    path: '/Users/dev/grassbag',
    branch: 'main',
    explicit: true,
    sessionCount: 3,
  );
  const wsOther = WorkspaceItem(
    id: 'ws-other',
    name: 'dsh-gbridge',
    path: '/Users/dev/dsh-gbridge',
    branch: 'main',
    explicit: true,
    sessionCount: 1,
  );
  return base.copyWith(
    onboardingCompleted: true,
    glassTier: glassTier,
    activeHostId: host.id,
    hosts: [base.localHost, host],
    connectionPhase: connectionPhase,
    hydratingDomains: false,
    loadingSessions: false,
    workspaces: const [wsMain, wsOther],
    sidebarWorkspaceFilter: wsMain.id,
    activeWorkspace: wsMain.id,
    activeSessionId: 's-running',
    pendingInteractions: pendingInboxCount > 0
        ? List.generate(
            pendingInboxCount,
            (i) => PendingInteraction(
              id: 'appr-$i',
              kind: 'approval',
              sessionId: 's-pending',
              payload: {'command': 'echo $i'},
            ),
          )
        : const [],
    sessions: [
      ChatSessionItem(
        id: 's-running',
        title: '精修会话抽屉 iOS 27 液态玻璃',
        group: '今天',
        workspaceId: wsMain.id,
        workspaceName: wsMain.name,
        cwd: wsMain.path,
        updatedAt: now - 30000,
        pinned: true,
        running: true,
      ),
      ChatSessionItem(
        id: 's-pending',
        title: '核对 Patrol R22 审批状态',
        group: '今天',
        workspaceId: wsMain.id,
        workspaceName: wsMain.name,
        cwd: wsMain.path,
        updatedAt: now - 180000,
        pendingApproval: true,
      ),
      ChatSessionItem(
        id: 's-cwd',
        title: '未归组目录会话示例',
        group: '昨天',
        cwd: '/Users/dev/sandbox-notes',
        updatedAt: now - 86400000,
      ),
      ChatSessionItem(
        id: 's-other-pending',
        title: '其他工作区待确认对话',
        group: '今天',
        workspaceId: wsOther.id,
        workspaceName: wsOther.name,
        cwd: wsOther.path,
        updatedAt: now - 360000,
        pendingApproval: true,
      ),
    ],
  );
}

Widget _wrapDrawerHarness({
  required ProviderContainer container,
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool isTabletDocked = false,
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
      home: Scaffold(
        body: SizedBox(
          width: isTabletDocked ? 280 : 332,
          height: 844,
          child: SessionsSidebar(
            isTabletDocked: isTabletDocked,
            onOpenTerminal: () {},
            onOpenFeatures: () {},
            onOpenSettings: () {},
            onOpenHostsSettings: () {},
          ),
        ),
      ),
    ),
  );
}

void _expectNoHeavyShadows(WidgetTester tester, Finder scope) {
  final decoratedBoxes = tester.widgetList<DecoratedBox>(
    find.descendant(of: scope, matching: find.byType(DecoratedBox)),
  );
  for (final box in decoratedBoxes) {
    final dec = box.decoration;
    List<BoxShadow>? shadows;
    if (dec is ShapeDecoration) {
      shadows = dec.shadows;
    } else if (dec is BoxDecoration) {
      shadows = dec.boxShadow;
    }
    if (shadows == null) continue;
    for (final s in shadows) {
      expect(
        s.blurRadius,
        lessThan(24.0),
        reason: 'Drawer must not render heavy dirty shadow (found blurRadius=${s.blurRadius})',
      );
    }
  }
}

void _expectAllFresnelSurfacesQuiet(WidgetTester tester, Finder scope) {
  final surfaces = tester.widgetList<GrassBagFresnelGlassSurface>(
    find.descendant(of: scope, matching: find.byType(GrassBagFresnelGlassSurface)),
  );
  expect(surfaces, isNotEmpty);
  for (final surface in surfaces) {
    expect(
      surface.elevated,
      isFalse,
      reason: 'Nested GrassBagFresnelGlassSurface inside drawer must set elevated: false',
    );
    expect(
      surface.paintTopSheen,
      isFalse,
      reason: 'Nested GrassBagFresnelGlassSurface inside drawer must set paintTopSheen: false',
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    GrassBagGlassConfig.thermalReliefLevel = 0;
    GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = false;
    GrassBagGlassConfig.supportsNativeShaderBackdropOverrideForTesting = false;
  });

  tearDown(() {
    GrassBagGlassConfig.thermalReliefLevel = 0;
    GrassBagGlassConfig.kyantLiquidEngineOverrideForTesting = null;
    GrassBagGlassConfig.supportsNativeShaderBackdropOverrideForTesting = null;
    debugDefaultTargetPlatformOverride = null;
  });

  group('R22-B2 SessionsSidebar phone drawer iOS 27 liquid glass', () {
    for (final spec in [
      (label: 'liquid', tier: GrassBagGlassTier.liquid, hc: false, expectLiveBlur: true),
      (label: 'frosted', tier: GrassBagGlassTier.frosted, hc: false, expectLiveBlur: true),
      (label: 'solid', tier: GrassBagGlassTier.solid, hc: false, expectLiveBlur: false),
      (label: 'highContrast', tier: GrassBagGlassTier.liquid, hc: true, expectLiveBlur: false),
    ]) {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        testWidgets(
          '${spec.label} (${brightness.name}): clean edges, quiet nested glass & phone radius 28',
          (tester) async {
            debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
            try {
              _configurePhoneViewport(tester);
              final container = ProviderContainer();
              final ctrl = container.read(appProvider.notifier);
              ctrl.state = _seedDrawerState(
                container.read(appProvider),
                glassTier: spec.tier,
                pendingInboxCount: 1,
              );

              await tester.pumpWidget(
                _wrapDrawerHarness(
                  container: container,
                  brightness: brightness,
                  tier: spec.tier,
                  highContrast: spec.hc,
                ),
              );
              await tester.pump(const Duration(milliseconds: 300));

              final drawerScope = find.byType(SessionsSidebar);
              final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

              // 1. No heavy dirty shadows (blurRadius >= 24) anywhere inside drawer.
              _expectNoHeavyShadows(tester, drawerScope);

              // 2. All nested GrassBagFresnelGlassSurface surfaces keep elevated=false & paintTopSheen=false.
              _expectAllFresnelSurfacesQuiet(tester, drawerScope);

              // 3. Hard redline: Phone drawer outer padding and 28pt corner radius remain untouched.
              final outerPadding = tester.widget<Padding>(
                find.descendant(of: drawerScope, matching: find.byType(Padding)).first,
              );
              expect(
                outerPadding.padding,
                equals(const EdgeInsets.fromLTRB(10, 50, 10, 40)),
              );

              if (spec.expectLiveBlur) {
                final bfFinder = find.descendant(
                  of: drawerScope,
                  matching: find.byType(BackdropFilter),
                );
                expect(bfFinder, findsOneWidget);
                final bf = tester.widget<BackdropFilter>(bfFinder);
                expect(
                  bf.filter,
                  equals(
                    ui.ImageFilter.blur(
                      sigmaX: 16,
                      sigmaY: 16,
                      tileMode: ui.TileMode.clamp,
                    ),
                  ),
                );

                // Outer ClipRSuperellipse maintains phone corner radius 28.
                final clip = tester.widget<ClipRSuperellipse>(
                  find
                      .descendant(of: drawerScope, matching: find.byType(ClipRSuperellipse))
                      .first,
                );
                expect(clip.borderRadius, equals(BorderRadius.circular(28)));

                // Outer DecoratedBox shadow & shape contract.
                final outerBox = tester.widget<DecoratedBox>(
                  find.descendant(of: drawerScope, matching: find.byType(DecoratedBox)).first,
                );
                final shapeDec = outerBox.decoration as ShapeDecoration;
                expect(
                  (shapeDec.shape as RoundedSuperellipseBorder).borderRadius,
                  equals(BorderRadius.circular(28)),
                );
                if (brightness == Brightness.dark) {
                  expect(shapeDec.shadows ?? const [], isEmpty);
                } else {
                  expect(shapeDec.shadows, isNotNull);
                  expect(shapeDec.shadows, hasLength(1));
                  expect(shapeDec.shadows!.first.blurRadius, lessThanOrEqualTo(16));
                }

                // Neutral drawerTint derived from t.cardSolid (zero hardcoded 0xFF101929 lerp).
                final outerFresnel = tester.widget<GrassBagFresnelGlassSurface>(
                  find
                      .descendant(
                        of: drawerScope,
                        matching: find.byType(GrassBagFresnelGlassSurface),
                      )
                      .first,
                );
                expect(outerFresnel.borderRadius, equals(28.0));
                expect(outerFresnel.elevated, isFalse);
                expect(outerFresnel.paintTopSheen, isFalse);
                final expectedTint = brightness == Brightness.dark
                    ? tokens.cardSolid.withValues(alpha: 0.38)
                    : tokens.cardSolid.withValues(alpha: 0.54);
                expect(outerFresnel.tintColor, equals(expectedTint));
              } else {
                expect(
                  find.descendant(of: drawerScope, matching: find.byType(BackdropFilter)),
                  findsNothing,
                );
                final glassFinder = find.descendant(
                  of: drawerScope,
                  matching: find.byType(GrassBagGlass),
                );
                expect(glassFinder, findsOneWidget);
                final glass = tester.widget<GrassBagGlass>(glassFinder);
                expect(glass.borderRadius, equals(28.0));
                expect(glass.elevated, isFalse);
                expect(glass.tier, equals(GrassBagGlassTier.solid));
              }

              await tester.pumpWidget(const SizedBox.shrink());
              container.dispose();
              await tester.pump(const Duration(milliseconds: 50));
            } finally {
              debugDefaultTargetPlatformOverride = null;
            }
          },
        );
      }
    }

    testWidgets(
      'non-live fallback branch honors effectiveTier under thermal throttling & elevated: false',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        try {
          _configurePhoneViewport(tester);
          // Force non-live fallback branch (native shader backdrop path).
          GrassBagGlassConfig.supportsNativeShaderBackdropOverrideForTesting = true;
          GrassBagGlassConfig.thermalReliefLevel = 2; // SEVERE: liquid -> frosted

          final container = ProviderContainer();
          final ctrl = container.read(appProvider.notifier);
          ctrl.state = _seedDrawerState(
            container.read(appProvider),
            glassTier: GrassBagGlassTier.liquid,
          );

          await tester.pumpWidget(
            _wrapDrawerHarness(
              container: container,
              brightness: Brightness.dark,
              tier: GrassBagGlassTier.liquid,
            ),
          );
          await tester.pump(const Duration(milliseconds: 250));

          final glass = tester.widget<GrassBagGlass>(
            find.descendant(
              of: find.byType(SessionsSidebar),
              matching: find.byType(GrassBagGlass),
            ),
          );
          expect(glass.tier, equals(GrassBagGlassTier.frosted));
          expect(glass.elevated, isFalse);
          expect(glass.borderRadius, equals(28.0));

          // CRITICAL thermal (level 3): liquid -> solid
          GrassBagGlassConfig.thermalReliefLevel = 3;
          await tester.pumpWidget(
            _wrapDrawerHarness(
              container: container,
              brightness: Brightness.light,
              tier: GrassBagGlassTier.liquid,
            ),
          );
          await tester.pump(const Duration(milliseconds: 250));

          final solidGlass = tester.widget<GrassBagGlass>(
            find.descendant(
              of: find.byType(SessionsSidebar),
              matching: find.byType(GrassBagGlass),
            ),
          );
          expect(solidGlass.tier, equals(GrassBagGlassTier.solid));
          expect(solidGlass.elevated, isFalse);
          expect(solidGlass.borderRadius, equals(28.0));

          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(milliseconds: 50));
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );

    testWidgets(
      'multi-select toolbar pills & offline banner keep elevated: false & paintTopSheen: false',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
        try {
          _configurePhoneViewport(tester);
          final container = ProviderContainer();
          final ctrl = container.read(appProvider.notifier);
          ctrl.state = _seedDrawerState(
            container.read(appProvider),
            glassTier: GrassBagGlassTier.liquid,
            connectionPhase: ConnectionPhase.disconnected,
          );

          await tester.pumpWidget(
            _wrapDrawerHarness(
              container: container,
              brightness: Brightness.dark,
              tier: GrassBagGlassTier.liquid,
            ),
          );
          await tester.pump(const Duration(milliseconds: 300));

          // Enter multi-select mode so the toolbar & action pills mount.
          await tester.tap(find.byTooltip('批量多选'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));

          // Select all visible sessions so archive/delete pills also mount.
          final selectAll = find.text('全选');
          expect(selectAll, findsOneWidget);
          await tester.tap(selectAll, warnIfMissed: false);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));

          final drawerScope = find.byType(SessionsSidebar);
          expect(find.text('完成'), findsOneWidget);
          _expectAllFresnelSurfacesQuiet(tester, drawerScope);
          _expectNoHeavyShadows(tester, drawerScope);

          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(milliseconds: 50));
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });
}
