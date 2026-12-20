import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart' show PendingInteraction;
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/drawer/sessions_drawer.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _macFontsLoaded = false;

Future<void> _loadRealMacOsFontsIfPresent() async {
  if (_macFontsLoaded) return;
  _macFontsLoaded = true;

  Future<void> loadSingle(String family, String path) async {
    final f = File(path);
    if (!f.existsSync()) return;
    try {
      final bytes = await f.readAsBytes();
      final loader = FontLoader(family)
        ..addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
      await loader.load();
    } catch (_) {}
  }

  await loadSingle('Roboto', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('.AppleSystemUIFont', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemText', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('CupertinoSystemDisplay', '/System/Library/Fonts/SFNS.ttf');
  await loadSingle('monospace', '/System/Library/Fonts/SFNSMono.ttf');
  await loadSingle('HiraginoSansGB', '/System/Library/Fonts/Hiragino Sans GB.ttc');
  await loadSingle(
    'ArialUnicode',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  );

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
              final ttf = File('${pkgDir.path}/assets/CupertinoIcons.ttf');
              if (ttf.existsSync()) {
                await loadSingle(
                  'packages/cupertino_icons/CupertinoIcons',
                  ttf.path,
                );
                await loadSingle('CupertinoIcons', ttf.path);
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }

  final candidateMaterialPaths = <String>[
    if (Platform.environment['FLUTTER_ROOT'] != null)
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    '/Users/cake/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  ];
  for (final p in candidateMaterialPaths) {
    if (File(p).existsSync()) {
      await loadSingle('MaterialIcons', p);
      break;
    }
  }
}

void _configureViewport(
  WidgetTester tester, {
  required Size size,
  EdgeInsets viewPadding = const EdgeInsets.only(top: 44, bottom: 34),
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = FakeViewPadding(
    top: viewPadding.top,
    bottom: viewPadding.bottom,
    left: viewPadding.left,
    right: viewPadding.right,
  );
  tester.view.padding = FakeViewPadding(
    top: viewPadding.top,
    bottom: viewPadding.bottom,
    left: viewPadding.left,
    right: viewPadding.right,
  );
  tester.view.viewInsets = FakeViewPadding.zero;
  addTearDown(tester.view.reset);
}

GrassBagAppState _seedDrawerState(
  GrassBagAppState base, {
  required GrassBagGlassTier glassTier,
  required bool isDark,
  int pendingInboxCount = 1,
}) {
  final now = DateTime(2026, 12, 20, 18, 15).millisecondsSinceEpoch;
  const host = ManagedHost(
    id: 'host-r38',
    isLocal: false,
    name: 'Mac Studio',
    address: 'https://mac-studio.local:8767',
    latency: '10ms',
    online: true,
    bridged: true,
    token: 'tok-r38',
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
    isDark: isDark,
    glassTier: glassTier,
    activeHostId: host.id,
    hosts: [base.localHost, host],
    connectionPhase: ConnectionPhase.connected,
    hydratingDomains: false,
    loadingSessions: false,
    workspaces: const [wsMain, wsOther],
    clearSidebarWorkspaceFilter: true,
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
        title: '精修 SessionsDrawer 液态玻璃',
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
        title: '核对三档无障碍材质与投影',
        group: '今天',
        workspaceId: wsMain.id,
        workspaceName: wsMain.name,
        cwd: wsMain.path,
        updatedAt: now - 180000,
        pendingApproval: true,
      ),
      ChatSessionItem(
        id: 's-idle',
        title: '清理冷蓝灰硬编码色值',
        group: '昨天',
        workspaceId: wsMain.id,
        workspaceName: wsMain.name,
        cwd: wsMain.path,
        updatedAt: now - 86400000,
      ),
      ChatSessionItem(
        id: 's-other',
        title: '工作区停靠侧栏回归验证',
        group: '今天',
        workspaceId: wsOther.id,
        workspaceName: wsOther.name,
        cwd: wsOther.path,
        updatedAt: now - 360000,
      ),
    ],
  );
}

Widget _buildAmbientBackdrop(GrassBagTokens t) {
  // High-saturation soft blobs behind the drawer so glass refraction vs solid
  // reduceTransparency/highContrast is unmistakably distinguishable.
  return Positioned.fill(
    child: DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: t.isDark
              ? const [Color(0xFF14181C), Color(0xFF1B191E), Color(0xFF101617)]
              : const [Color(0xFFF6F7F8), Color(0xFFF0F4F3), Color(0xFFF8F4F0)],
        ),
      ),
      child: Stack(
        children: [
          Positioned(
            top: 90,
            left: -30,
            child: Container(
              width: 240,
              height: 240,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: t.primary.withValues(alpha: t.isDark ? 0.34 : 0.24),
              ),
            ),
          ),
          Positioned(
            top: 300,
            left: 110,
            child: Container(
              width: 220,
              height: 220,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: t.warn.withValues(alpha: t.isDark ? 0.24 : 0.20),
              ),
            ),
          ),
          Positioned(
            bottom: 120,
            left: 20,
            child: Container(
              width: 200,
              height: 200,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: t.ok.withValues(alpha: t.isDark ? 0.22 : 0.18),
              ),
            ),
          ),
          Positioned(
            left: 220,
            right: 24,
            top: 150,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Container(
                  width: 150,
                  height: 52,
                  decoration: BoxDecoration(
                    color: t.primary.withValues(alpha: t.isDark ? 0.42 : 0.28),
                    borderRadius: BorderRadius.circular(18),
                  ),
                ),
                const SizedBox(height: 16),
                Container(
                  width: 180,
                  height: 92,
                  decoration: BoxDecoration(
                    color: t.isDark
                        ? Colors.white.withValues(alpha: 0.10)
                        : Colors.white.withValues(alpha: 0.85),
                    borderRadius: BorderRadius.circular(18),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}

Widget _wrapDrawerHarness({
  required ProviderContainer container,
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool isTabletDocked = false,
  bool withBackdrop = false,
  bool realFonts = false,
  GlobalKey? boundaryKey,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  final theme = realFonts
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['Roboto', 'ArialUnicode'],
          ),
        )
      : baseTheme;

  final sidebar = SessionsSidebar(
    isTabletDocked: isTabletDocked,
    dockedWidth: 304,
    onOpenTerminal: () {},
    onOpenFeatures: () {},
    onOpenSettings: () {},
    onOpenHostsSettings: () {},
  );

  final bodyContent = withBackdrop
      ? Stack(
          children: [
            _buildAmbientBackdrop(tokens),
            Align(
              alignment: Alignment.centerLeft,
              child: SizedBox(
                width: isTabletDocked ? 304 : 332,
                height: double.infinity,
                child: sidebar,
              ),
            ),
          ],
        )
      : SizedBox(
          width: isTabletDocked ? 304 : 332,
          height: 844,
          child: sidebar,
        );

  final app = UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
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
        backgroundColor: withBackdrop ? Colors.transparent : tokens.bgSolid,
        body: bodyContent,
      ),
    ),
  );

  if (boundaryKey != null) {
    return RepaintBoundary(key: boundaryKey, child: app);
  }
  return app;
}

Future<void> _captureBoundaryPng(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String outPath, {
  double pixelRatio = 2.0,
}) async {
  final boundary =
      boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final img =
      await tester.runAsync(() => boundary.toImage(pixelRatio: pixelRatio));
  final data = await tester
      .runAsync(() => img!.toByteData(format: ui.ImageByteFormat.png));
  final f = File(outPath);
  f.parent.createSync(recursive: true);
  f.writeAsBytesSync(data!.buffer.asUint8List());
  img!.dispose();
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

  group('R38-B2 SessionsDrawer three-tier accessibility & neutral glass', () {
    for (final spec in [
      (
        label: 'liquid',
        tier: GrassBagGlassTier.liquid,
        hc: false,
        rt: false,
        expectLiveBlur: true,
        expectSolidKey: false,
      ),
      (
        label: 'reduceTransparency',
        tier: GrassBagGlassTier.liquid,
        hc: false,
        rt: true,
        expectLiveBlur: false,
        expectSolidKey: true,
      ),
      (
        label: 'highContrast',
        tier: GrassBagGlassTier.liquid,
        hc: true,
        rt: false,
        expectLiveBlur: false,
        expectSolidKey: true,
      ),
      (
        label: 'solid',
        tier: GrassBagGlassTier.solid,
        hc: false,
        rt: false,
        expectLiveBlur: false,
        expectSolidKey: true,
      ),
    ]) {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        testWidgets(
          'Phone drawer ${spec.label} (${brightness.name})',
          (tester) async {
            debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
            try {
              _configureViewport(tester, size: const Size(390, 844));
              final container = ProviderContainer();
              final ctrl = container.read(appProvider.notifier);
              ctrl.state = _seedDrawerState(
                container.read(appProvider),
                glassTier: spec.tier,
                isDark: brightness == Brightness.dark,
              );

              await tester.pumpWidget(
                _wrapDrawerHarness(
                  container: container,
                  brightness: brightness,
                  tier: spec.tier,
                  highContrast: spec.hc,
                  reduceTransparency: spec.rt,
                ),
              );
              await tester.pump(const Duration(milliseconds: 300));

              final scope = find.byType(SessionsSidebar);
              final tokens =
                  GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

              // Outer phone padding & radius remain unchanged.
              final outerPadding = tester.widget<Padding>(
                find.descendant(of: scope, matching: find.byType(Padding)).first,
              );
              expect(
                outerPadding.padding,
                equals(const EdgeInsets.fromLTRB(10, 50, 10, 40)),
              );

              if (spec.expectLiveBlur) {
                expect(
                  find.descendant(
                    of: scope,
                    matching: find.byType(BackdropFilter),
                  ),
                  findsOneWidget,
                );
                expect(
                  find.byKey(const ValueKey('sessions-phone-solid-drawer')),
                  findsNothing,
                );
                final outerBox = tester.widget<DecoratedBox>(
                  find
                      .descendant(of: scope, matching: find.byType(DecoratedBox))
                      .first,
                );
                final shapeDec = outerBox.decoration as ShapeDecoration;
                if (brightness == Brightness.dark) {
                  expect(shapeDec.shadows ?? const [], isEmpty);
                } else {
                  expect(shapeDec.shadows, hasLength(1));
                  final shadow = shapeDec.shadows!.first;
                  expect(shadow.color, equals(Colors.black.withValues(alpha: 0.06)));
                  expect(shadow.color, isNot(equals(const Color(0x0E0A1424))));
                  expect(shadow.blurRadius, equals(12));
                  expect(shadow.offset, equals(const Offset(0, 4)));
                }
              } else {
                expect(
                  find.descendant(
                    of: scope,
                    matching: find.byType(BackdropFilter),
                  ),
                  findsNothing,
                );
                final solidKeyFinder =
                    find.byKey(const ValueKey('sessions-phone-solid-drawer'));
                expect(solidKeyFinder, findsOneWidget);
                final solidBox = tester.widget<DecoratedBox>(solidKeyFinder);
                final solidDec = solidBox.decoration as ShapeDecoration;
                expect(solidDec.shadows ?? const [], isEmpty);
                final solidShape = solidDec.shape as RoundedSuperellipseBorder;
                expect(solidShape.borderRadius, equals(BorderRadius.circular(28)));
                if (spec.hc) {
                  expect(solidShape.side.color, equals(tokens.sepStrong));
                  expect(solidShape.side.width, equals(1.0));
                }

                final glass = tester.widget<GrassBagGlass>(
                  find.descendant(
                    of: scope,
                    matching: find.byType(GrassBagGlass),
                  ),
                );
                expect(glass.tier, equals(GrassBagGlassTier.solid));
                expect(glass.tintColor, equals(tokens.cardSolid));
                expect(glass.elevated, isFalse);
                expect(glass.borderRadius, equals(28.0));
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

    for (final brightness in [Brightness.light, Brightness.dark]) {
      for (final mode in [
        (label: 'liquid', tier: GrassBagGlassTier.liquid, hc: false, rt: false),
        (
          label: 'reduceTransparency',
          tier: GrassBagGlassTier.liquid,
          hc: false,
          rt: true,
        ),
        (
          label: 'highContrast',
          tier: GrassBagGlassTier.liquid,
          hc: true,
          rt: false,
        ),
      ]) {
        testWidgets(
          'iPad docked sidebar ${mode.label} (${brightness.name}) uses neutral theme tokens',
          (tester) async {
            debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
            try {
              _configureViewport(
                tester,
                size: const Size(1194, 834),
                viewPadding: const EdgeInsets.only(top: 24, bottom: 20),
              );
              final container = ProviderContainer();
              final ctrl = container.read(appProvider.notifier);
              ctrl.state = _seedDrawerState(
                container.read(appProvider),
                glassTier: mode.tier,
                isDark: brightness == Brightness.dark,
              );

              await tester.pumpWidget(
                _wrapDrawerHarness(
                  container: container,
                  brightness: brightness,
                  tier: mode.tier,
                  highContrast: mode.hc,
                  reduceTransparency: mode.rt,
                  isTabletDocked: true,
                ),
              );
              await tester.pump(const Duration(milliseconds: 300));

              final tokens =
                  GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
              final dockFinder =
                  find.byKey(const ValueKey('sessions-flush-docked-sidebar'));
              expect(dockFinder, findsOneWidget);
              final dockDec =
                  tester.widget<DecoratedBox>(dockFinder).decoration
                      as BoxDecoration;
              final isSolid = mode.rt || mode.hc;
              final expectedBg = isSolid
                  ? tokens.sidebarDocked
                  : (brightness == Brightness.dark
                      ? tokens.sidebarDocked.withValues(alpha: 0.56)
                      : Colors.white.withValues(alpha: 0.54));
              expect(dockDec.color, equals(expectedBg));
              expect(
                dockDec.color,
                isNot(equals(const Color(0xFF0E1624).withValues(alpha: 0.56))),
              );
              expect(dockDec.boxShadow, isNull);
              expect(
                (dockDec.border! as Border).right.width,
                equals(mode.hc ? 1.0 : 0.5),
              );

              // Search innerWell uses neutral black alpha on light mode.
              final searchSurface = tester.widget<GrassBagFresnelGlassSurface>(
                find.byKey(const ValueKey('pad-sidebar-search-surface')),
              );
              expect(
                searchSurface.tintColor,
                equals(
                  brightness == Brightness.dark
                      ? Colors.white.withValues(alpha: 0.085)
                      : Colors.black.withValues(alpha: 0.06),
                ),
              );

              // Verify zero residual cold blue-gray count pill colors in tree.
              final coldPill = find.byWidgetPredicate((w) {
                if (w is! Container) return false;
                final d = w.decoration;
                if (d is ShapeDecoration) {
                  return d.color ==
                      const Color(0xFF0F2236).withValues(alpha: 0.05);
                }
                return false;
              });
              expect(coldPill, findsNothing);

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

    for (final brightness in [Brightness.light, Brightness.dark]) {
      testWidgets(
        'Swipe archive action capsule (${brightness.name}) drops cold blue-gray hex',
        (tester) async {
          debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
          try {
            _configureViewport(tester, size: const Size(390, 844));
            final container = ProviderContainer();
            final ctrl = container.read(appProvider.notifier);
            ctrl.state = _seedDrawerState(
              container.read(appProvider),
              glassTier: GrassBagGlassTier.liquid,
              isDark: brightness == Brightness.dark,
            );

            await tester.pumpWidget(
              _wrapDrawerHarness(
                container: container,
                brightness: brightness,
                tier: GrassBagGlassTier.liquid,
              ),
            );
            await tester.pump(const Duration(milliseconds: 300));

            final rowFinder = find.text('清理冷蓝灰硬编码色值');
            expect(rowFinder, findsOneWidget);
            await tester.drag(rowFinder, const Offset(-130, 0));
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 120));

            final tokens =
                GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
            final archiveFinder =
                find.byKey(const ValueKey('swipe-archive-s-idle'));
            expect(archiveFinder, findsOneWidget);
            final pillBox = tester.widget<DecoratedBox>(
              find.descendant(
                of: archiveFinder,
                matching: find.byType(DecoratedBox),
              ),
            );
            final pillColor = (pillBox.decoration as ShapeDecoration).color!;
            final expectedPill = brightness == Brightness.dark
                ? Color.lerp(tokens.cardSolid, Colors.white, 0.16)!
                : tokens.text2;
            expect(pillColor, equals(expectedPill));
            expect(pillColor, isNot(equals(const Color(0xFF3D4B66))));
            expect(pillColor, isNot(equals(const Color(0xFF5A6B86))));

            await tester.pumpWidget(const SizedBox.shrink());
            container.dispose();
            await tester.pump(const Duration(milliseconds: 50));
          } finally {
            debugDefaultTargetPlatformOverride = null;
          }
        },
      );
    }

    testWidgets(
      'Capture 2x review screenshots (opt-in via R38_CAPTURE_DIR)',
      (tester) async {
        final outDir = Platform.environment['R38_CAPTURE_DIR'];
        if (outDir == null || outDir.isEmpty) return;

      await tester.runAsync(() => _loadRealMacOsFontsIfPresent());
        debugDefaultTargetPlatformOverride = TargetPlatform.iOS;

        final scenarios = [
          (
            name: 'phone_light_liquid',
            size: const Size(390, 844),
            pad: const EdgeInsets.only(top: 44, bottom: 34),
            brightness: Brightness.light,
            tier: GrassBagGlassTier.liquid,
            hc: false,
            rt: false,
            docked: false,
          ),
          (
            name: 'phone_dark_liquid',
            size: const Size(390, 844),
            pad: const EdgeInsets.only(top: 44, bottom: 34),
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.liquid,
            hc: false,
            rt: false,
            docked: false,
          ),
          (
            name: 'phone_light_reduce_transparency',
            size: const Size(390, 844),
            pad: const EdgeInsets.only(top: 44, bottom: 34),
            brightness: Brightness.light,
            tier: GrassBagGlassTier.liquid,
            hc: false,
            rt: true,
            docked: false,
          ),
          (
            name: 'phone_dark_high_contrast',
            size: const Size(390, 844),
            pad: const EdgeInsets.only(top: 44, bottom: 34),
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.liquid,
            hc: true,
            rt: false,
            docked: false,
          ),
          (
            name: 'ipad_dark_liquid',
            size: const Size(440, 834),
            pad: const EdgeInsets.only(top: 24, bottom: 20),
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.liquid,
            hc: false,
            rt: false,
            docked: true,
          ),
          (
            name: 'ipad_light_liquid',
            size: const Size(440, 834),
            pad: const EdgeInsets.only(top: 24, bottom: 20),
            brightness: Brightness.light,
            tier: GrassBagGlassTier.liquid,
            hc: false,
            rt: false,
            docked: true,
          ),
        ];

        try {
          for (final s in scenarios) {
            _configureViewport(tester, size: s.size, viewPadding: s.pad);
            final boundaryKey = GlobalKey();
            final container = ProviderContainer();
            final ctrl = container.read(appProvider.notifier);
            ctrl.state = _seedDrawerState(
              container.read(appProvider),
              glassTier: s.tier,
              isDark: s.brightness == Brightness.dark,
            );

            await tester.pumpWidget(
              _wrapDrawerHarness(
                container: container,
                brightness: s.brightness,
                tier: s.tier,
                highContrast: s.hc,
                reduceTransparency: s.rt,
                isTabletDocked: s.docked,
                withBackdrop: true,
                realFonts: true,
                boundaryKey: boundaryKey,
              ),
            );
            await tester.pump(const Duration(milliseconds: 350));

            await _captureBoundaryPng(
              tester,
              boundaryKey,
              '$outDir/${s.name}.png',
              pixelRatio: 2.0,
            );

            await tester.pumpWidget(const SizedBox.shrink());
            container.dispose();
            await tester.pump(const Duration(milliseconds: 50));
          }
        } finally {
          debugDefaultTargetPlatformOverride = null;
        }
      },
    );
  });
}
