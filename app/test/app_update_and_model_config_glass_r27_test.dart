import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/services/app_update_service.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/settings/app_update_sheet.dart';
import 'package:grassbag/ui/settings/model_config_view.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _R27StaticController extends GrassBagController {
  _R27StaticController(
    GrassBagAppState Function(GrassBagAppState base) configure, {
    GrassBagGlassTier glassTier = GrassBagGlassTier.liquid,
  }) {
    state = configure(state.copyWith(glassTier: glassTier));
  }

  @override
  Future<List<AppUpdateMirrorProbeResult>> probeAppUpdateMirrors({
    bool force = false,
  }) async =>
      state.appUpdateMirrorResults;
}

final _r27Release = AppReleaseInfo(
  tagName: 'v2.4.0',
  versionName: '2.4.0',
  buildNumber: 20,
  title: 'GrassBag v2.4.0',
  body: '## 重点升级\n'
      '- 应用更新弹窗与模型配置页升级为清透液态玻璃\n'
      '- 去除非高对比度无条件 0.5px 硬描边，层次更柔和\n'
      '- 完整适配 liquid / frosted / solid 三档材质',
  htmlUrl: 'https://github.com/moduqishi/grassbag/releases/tag/v2.4.0',
  publishedAt: DateTime(2026, 12, 19, 10, 0),
  apkName: 'grassbag-v2.4.0+20-arm64-v8a.apk',
  apkSizeBytes: 188 * 1024 * 1024,
  apkDownloadUrl:
      'https://github.com/moduqishi/grassbag/releases/download/v2.4.0/grassbag-v2.4.0+20-arm64-v8a.apk',
);

final _r27Mirrors = <AppUpdateMirrorProbeResult>[
  AppUpdateMirrorProbeResult(
    uri: Uri.parse('https://hk.gh-proxy.org/apk'),
    label: '线路四',
    ok: true,
    latencyMs: 58,
    bytesPerSecond: 12.1 * 1024 * 1024,
    bytesSampled: 256 * 1024,
  ),
  AppUpdateMirrorProbeResult(
    uri: Uri.parse('https://ghfast.top/apk'),
    label: '线路二',
    ok: true,
    latencyMs: 112,
    bytesPerSecond: 6.4 * 1024 * 1024,
    bytesSampled: 256 * 1024,
  ),
];

const _r27ModelGroups = <ModelCatalogGroup>[
  ModelCatalogGroup(
    id: 'deepseek',
    name: 'DeepSeek 官方',
    models: [
      ModelCatalogEntry(
        id: 'deepseek-reasoner',
        name: 'DeepSeek Reasoner',
        providerId: 'deepseek',
        providerName: 'DeepSeek 官方',
        contextWindow: 128000,
        maxTokens: 16384,
      ),
      ModelCatalogEntry(
        id: 'deepseek-chat',
        name: 'DeepSeek Chat',
        providerId: 'deepseek',
        providerName: 'DeepSeek 官方',
        contextWindow: 128000,
        maxTokens: 8192,
        efforts: [
          ModelEffortOption(id: 'low', name: '低'),
          ModelEffortOption(id: 'high', name: '高'),
        ],
        defaultEffort: 'high',
      ),
    ],
  ),
];

const _r27Providers = <ProviderCredentialItem>[
  ProviderCredentialItem(
    id: 'deepseek-official',
    name: 'DeepSeek 官方',
    description: 'openai-completions',
    settingsNs: 'deepseek',
    baseUrl: 'https://api.deepseek.com',
    envRef: 'DEEPSEEK_API_KEY',
    configured: true,
    modelsCount: 2,
  ),
  ProviderCredentialItem(
    id: 'openai',
    name: 'OpenAI',
    description: 'openai-responses',
    settingsNs: 'pi-ai',
    baseUrl: 'https://api.openai.com/v1',
    envRef: 'OPENAI_API_KEY',
    configured: false,
    modelsCount: 0,
  ),
];

void _configureViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
  addTearDown(tester.view.reset);
}

Widget _wrapR27TestApp({
  required ProviderContainer container,
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required Widget child,
  bool highContrast = false,
}) {
  final theme =
      GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  return UncontrolledProviderScope(
    container: container,
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: theme,
        builder: (context, appChild) {
          final mq = MediaQuery.of(context);
          return MediaQuery(
            data: mq.copyWith(highContrast: highContrast),
            child: GrassBagGlassTierScope(
              tier: tier,
              child: GlassAccessibilityScope(
                child: GrassBagGlobalToastHost(
                  child: appChild ?? const SizedBox.shrink(),
                ),
              ),
            ),
          );
        },
        home: child,
      ),
    ),
  );
}

BorderSide? _extractShapeSide(Decoration? decoration) {
  if (decoration is ShapeDecoration) {
    final shape = decoration.shape;
    if (shape is StadiumBorder) return shape.side;
    if (shape is CircleBorder) return shape.side;
    if (shape is RoundedSuperellipseBorder) return shape.side;
    if (shape is RoundedRectangleBorder) return shape.side;
  }
  return null;
}

Color? _extractShapeFill(Decoration? decoration) {
  if (decoration is ShapeDecoration) return decoration.color;
  return null;
}

File _resolveRepoFile(String relativeFromApp) {
  final direct = File(relativeFromApp);
  if (direct.existsSync()) return direct;
  return File('app/$relativeFromApp');
}

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
  });

  group('R27-B1 AppUpdateSheet & AppAboutAndUpdateView glass borderless & tiers', () {
    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        testWidgets(
            'no unconditional 0.5px hard border in ${tier.name} (${brightness.name})',
            (tester) async {
          _configureViewport(tester);
          final ctrl = _R27StaticController(
            (s) => s.copyWith(
              glassTier: tier,
              appVersion: '2.3.1',
              appBuildNumber: 10,
              appUpdateInfo: _r27Release,
              appUpdateDownloading: true,
              appUpdateDownloadProgress: 0.62,
              appUpdateDownloadBytes: 116 * 1024 * 1024,
              appUpdateTotalBytes: 188 * 1024 * 1024,
              appUpdateDownloadSpeedBytesPerSec: 9 * 1024 * 1024,
              appUpdateDownloadSource: '线路四',
              appUpdateMirrorResults: _r27Mirrors,
            ),
            glassTier: tier,
          );
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(
            _wrapR27TestApp(
              container: container,
              brightness: brightness,
              tier: tier,
              highContrast: false,
              child: GrassBagGlassPage(
                child: Scaffold(
                  backgroundColor: Colors.transparent,
                  body: Stack(
                    children: [
                      const Positioned.fill(
                        child: SingleChildScrollView(
                          padding: EdgeInsets.fromLTRB(16, 114, 16, 40),
                          child: AppAboutAndUpdateView(),
                        ),
                      ),
                      Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: GrassBagUnifiedHeader(
                          title: '关于与更新',
                          tier: tier,
                          onBack: () {},
                          trailing: Consumer(
                            builder: (ctx, ref, _) => GrassBagGlassCircleButton(
                              key: ValueKey('open-${tier.name}-${brightness.name}'),
                              icon: CupertinoIcons.arrow_down_circle,
                              tier: tier,
                              useOwnLayer: false,
                              onTap: () => showAppUpdateSheet(ctx, ref),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 220));
          expect(tester.takeException(), isNull);

          // Check version pill on AppAboutAndUpdateView is borderless.
          final aboutPillContainer = tester.widget<Container>(
            find.descendant(
              of: find.byKey(const ValueKey('app-about-version-pill')),
              matching: find.byType(Container),
            ),
          );
          expect(
            _extractShapeSide(aboutPillContainer.decoration),
            BorderSide.none,
          );

          // Open the bottom sheet and inspect status pill, version pill, mirror chips & progress track.
          await tester.tap(find.byKey(ValueKey('open-${tier.name}-${brightness.name}')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 360));
          expect(tester.takeException(), isNull);

          final sheetPillContainer = tester.widget<Container>(
            find.descendant(
              of: find.byKey(const ValueKey('update-sheet-version-pill')),
              matching: find.byType(Container),
            ),
          );
          expect(
            _extractShapeSide(sheetPillContainer.decoration),
            BorderSide.none,
          );

          // Status pill ("可更新" / "自动优选") must be borderless.
          for (final label in ['可更新', '自动优选']) {
            final statusPillContainer = find
                .ancestor(
                  of: find.text(label),
                  matching: find.byType(Container),
                )
                .first;
            final w = tester.widget<Container>(statusPillContainer);
            expect(
              _extractShapeSide(w.decoration),
              BorderSide.none,
              reason: '$label status pill must be borderless in ${tier.name}',
            );
          }

          // Mirror chip must be borderless.
          final mirrorChipBox = find
              .ancestor(
                of: find.text('线路四'),
                matching: find.byType(DecoratedBox),
              )
              .first;
          expect(
            _extractShapeSide(tester.widget<DecoratedBox>(mirrorChipBox).decoration),
            BorderSide.none,
          );

          // Progress bar track must be borderless.
          final sheetTrack = find
              .byWidgetPredicate(
                (w) =>
                    w is Container &&
                    w.decoration is ShapeDecoration &&
                    (w.decoration as ShapeDecoration).shape is StadiumBorder &&
                    w.constraints?.minHeight == 6.5,
              )
              .first;
          expect(
            _extractShapeSide(tester.widget<Container>(sheetTrack).decoration),
            BorderSide.none,
          );
        });
      }
    }

    testWidgets('highContrast restores 1.0px t.sepStrong hairlines', (tester) async {
      _configureViewport(tester);
      final t = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
      final ctrl = _R27StaticController(
        (s) => s.copyWith(
          glassTier: GrassBagGlassTier.frosted,
          appVersion: '2.3.1',
          appBuildNumber: 10,
          appUpdateInfo: _r27Release,
          appUpdateDownloading: true,
          appUpdateDownloadProgress: 0.5,
          appUpdateDownloadBytes: 94 * 1024 * 1024,
          appUpdateTotalBytes: 188 * 1024 * 1024,
          appUpdateMirrorResults: _r27Mirrors,
        ),
        glassTier: GrassBagGlassTier.frosted,
      );
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _wrapR27TestApp(
          container: container,
          brightness: Brightness.dark,
          tier: GrassBagGlassTier.frosted,
          highContrast: true,
          child: GrassBagGlassPage(
            child: Scaffold(
              backgroundColor: Colors.transparent,
              body: Column(
                children: [
                  const Expanded(
                    child: SingleChildScrollView(
                      padding: EdgeInsets.all(16),
                      child: AppAboutAndUpdateView(),
                    ),
                  ),
                  Consumer(
                    builder: (ctx, ref, _) => CupertinoButton(
                      key: const ValueKey('hc-open-sheet'),
                      onPressed: () => showAppUpdateSheet(ctx, ref),
                      child: const Text('open'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 220));

      final aboutPillContainer = tester.widget<Container>(
        find.descendant(
          of: find.byKey(const ValueKey('app-about-version-pill')),
          matching: find.byType(Container),
        ),
      );
      final aboutSide = _extractShapeSide(aboutPillContainer.decoration);
      expect(aboutSide?.width, 1.0);
      expect(aboutSide?.color, t.sepStrong);

      await tester.tap(find.byKey(const ValueKey('hc-open-sheet')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 360));

      final sheetPillContainer = tester.widget<Container>(
        find.descendant(
          of: find.byKey(const ValueKey('update-sheet-version-pill')),
          matching: find.byType(Container),
        ),
      );
      final sheetSide = _extractShapeSide(sheetPillContainer.decoration);
      expect(sheetSide?.width, 1.0);
      expect(sheetSide?.color, t.sepStrong);

      final mirrorChipBox = find
          .ancestor(
            of: find.text('线路四'),
            matching: find.byType(DecoratedBox),
          )
          .first;
      final chipSide =
          _extractShapeSide(tester.widget<DecoratedBox>(mirrorChipBox).decoration);
      expect(chipSide?.width, 1.0);
      expect(chipSide?.color, t.sepStrong);
    });

    testWidgets('three-tier fill alpha increases monotonically liquid < frosted < solid',
        (tester) async {
      final alphas = <GrassBagGlassTier, double>{};
      for (final tier in GrassBagGlassTier.values) {
        _configureViewport(tester);
        final ctrl = _R27StaticController(
          (s) => s.copyWith(
            glassTier: tier,
            appVersion: '2.3.1',
            appBuildNumber: 10,
            appUpdateInfo: _r27Release,
          ),
          glassTier: tier,
        );
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapR27TestApp(
            container: container,
            brightness: Brightness.dark,
            tier: tier,
            highContrast: false,
            child: const GrassBagGlassPage(
              child: Scaffold(
                backgroundColor: Colors.transparent,
                body: SingleChildScrollView(
                  padding: EdgeInsets.all(16),
                  child: AppAboutAndUpdateView(),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final pill = tester.widget<Container>(
          find.descendant(
            of: find.byKey(const ValueKey('app-about-version-pill')),
            matching: find.byType(Container),
          ),
        );
        alphas[tier] = _extractShapeFill(pill.decoration)!.a;
      }

      expect(alphas[GrassBagGlassTier.liquid]!, lessThan(alphas[GrassBagGlassTier.frosted]!));
      expect(alphas[GrassBagGlassTier.frosted]!, lessThan(alphas[GrassBagGlassTier.solid]!));
    });
  });

  group('R27-B1 DshModelConfigView glass borderless, three tiers & highContrast', () {
    for (final tier in GrassBagGlassTier.values) {
      testWidgets('active & empty states are borderless in ${tier.name} (light & dark)',
          (tester) async {
        for (final brightness in [Brightness.light, Brightness.dark]) {
          _configureViewport(tester);
          // 1. Active model view (tests _ModelInsetWell, _ModelNeutralPill, _ModelIconCircleButton, _ModelFrostedIconBadge)
          {
            final ctrl = _R27StaticController(
              (s) => s.copyWith(
                glassTier: tier,
                connectionPhase: ConnectionPhase.connected,
                modelGroups: _r27ModelGroups,
                providerCredentials: _r27Providers,
                activeModelProvider: 'deepseek',
                activeModelId: 'deepseek-reasoner',
                modelName: 'DeepSeek Reasoner',
                modelShort: 'R1',
              ),
              glassTier: tier,
            );
            final container = ProviderContainer(
              overrides: [appProvider.overrideWith((_) => ctrl)],
            );
            addTearDown(container.dispose);

            await tester.pumpWidget(
              _wrapR27TestApp(
                container: container,
                brightness: brightness,
                tier: tier,
                highContrast: false,
                child: const GrassBagGlassPage(
                  child: Scaffold(
                    backgroundColor: Colors.transparent,
                    body: SingleChildScrollView(
                      padding: EdgeInsets.all(16),
                      child: DshModelConfigView(),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 220));
            expect(tester.takeException(), isNull);

            // Check _ModelInsetWell ("当前模型不支持调节思考深度")
            final wellContainer = find
                .ancestor(
                  of: find.text('当前模型不支持调节思考深度'),
                  matching: find.byType(Container),
                )
                .first;
            expect(
              _extractShapeSide(tester.widget<Container>(wellContainer).decoration),
              BorderSide.none,
            );

            // Check _ModelNeutralPill ("2 模型")
            final pillContainer = find
                .ancestor(
                  of: find.text('2 模型'),
                  matching: find.byType(Container),
                )
                .first;
            expect(
              _extractShapeSide(tester.widget<Container>(pillContainer).decoration),
              BorderSide.none,
            );

            // Check _ModelIconCircleButton (refresh icon)
            final circleContainers = tester.widgetList<Container>(
              find.byWidgetPredicate(
                (w) =>
                    w is Container &&
                    w.decoration is ShapeDecoration &&
                    (w.decoration as ShapeDecoration).shape is CircleBorder &&
                    w.constraints?.minWidth == 32 &&
                    w.constraints?.minHeight == 32,
              ),
            );
            expect(circleContainers, isNotEmpty);
            for (final c in circleContainers) {
              expect(_extractShapeSide(c.decoration), BorderSide.none);
            }

            // Check _ModelFrostedIconBadge (36x36 / 38x38 superellipse icon badges)
            final badgeContainers = tester.widgetList<Container>(
              find.byWidgetPredicate(
                (w) =>
                    w is Container &&
                    w.decoration is ShapeDecoration &&
                    (w.decoration as ShapeDecoration).shape is RoundedSuperellipseBorder &&
                    (w.constraints?.minWidth == 36 || w.constraints?.minWidth == 38),
              ),
            );
            expect(badgeContainers, isNotEmpty);
            for (final c in badgeContainers) {
              expect(_extractShapeSide(c.decoration), BorderSide.none);
            }
          }

          // 2. Empty offline hero view (tests _ModelFramelessEmptyHero badge)
          {
            final ctrl = _R27StaticController(
              (s) => s.copyWith(
                glassTier: tier,
                connectionPhase: ConnectionPhase.disconnected,
                modelGroups: const [],
                providerCredentials: const [],
              ),
              glassTier: tier,
            );
            final container = ProviderContainer(
              overrides: [appProvider.overrideWith((_) => ctrl)],
            );
            addTearDown(container.dispose);

            await tester.pumpWidget(
              _wrapR27TestApp(
                container: container,
                brightness: brightness,
                tier: tier,
                highContrast: false,
                child: const GrassBagGlassPage(
                  child: Scaffold(
                    backgroundColor: Colors.transparent,
                    body: SingleChildScrollView(
                      padding: EdgeInsets.all(16),
                      child: DshModelConfigView(),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 220));
            expect(tester.takeException(), isNull);

            final heroBadge = tester.widget<Container>(
              find.byKey(const ValueKey('model-config-offline-hero-badge')),
            );
            expect(_extractShapeSide(heroBadge.decoration), BorderSide.none);
          }
        }
      });
    }

    testWidgets('highContrast restores 1.0px t.sepStrong borders across model config primitives',
        (tester) async {
      _configureViewport(tester);
      final t = GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);

      // Active state
      {
        final ctrl = _R27StaticController(
          (s) => s.copyWith(
            glassTier: GrassBagGlassTier.frosted,
            connectionPhase: ConnectionPhase.connected,
            modelGroups: _r27ModelGroups,
            providerCredentials: _r27Providers,
            activeModelProvider: 'deepseek',
            activeModelId: 'deepseek-reasoner',
            modelName: 'DeepSeek Reasoner',
            modelShort: 'R1',
          ),
          glassTier: GrassBagGlassTier.frosted,
        );
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapR27TestApp(
            container: container,
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.frosted,
            highContrast: true,
            child: const GrassBagGlassPage(
              child: Scaffold(
                backgroundColor: Colors.transparent,
                body: SingleChildScrollView(
                  padding: EdgeInsets.all(16),
                  child: DshModelConfigView(),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final well = tester.widget<Container>(
          find
              .ancestor(
                of: find.text('当前模型不支持调节思考深度'),
                matching: find.byType(Container),
              )
              .first,
        );
        expect(_extractShapeSide(well.decoration)?.width, 1.0);
        expect(_extractShapeSide(well.decoration)?.color, t.sepStrong);

        final pill = tester.widget<Container>(
          find
              .ancestor(
                of: find.text('2 模型'),
                matching: find.byType(Container),
              )
              .first,
        );
        expect(_extractShapeSide(pill.decoration)?.width, 1.0);
        expect(_extractShapeSide(pill.decoration)?.color, t.sepStrong);
      }

      // Offline hero state
      {
        final ctrl = _R27StaticController(
          (s) => s.copyWith(
            glassTier: GrassBagGlassTier.frosted,
            connectionPhase: ConnectionPhase.disconnected,
            modelGroups: const [],
            providerCredentials: const [],
          ),
          glassTier: GrassBagGlassTier.frosted,
        );
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapR27TestApp(
            container: container,
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.frosted,
            highContrast: true,
            child: const GrassBagGlassPage(
              child: Scaffold(
                backgroundColor: Colors.transparent,
                body: SingleChildScrollView(
                  padding: EdgeInsets.all(16),
                  child: DshModelConfigView(),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final heroBadge = tester.widget<Container>(
          find.byKey(const ValueKey('model-config-offline-hero-badge')),
        );
        expect(_extractShapeSide(heroBadge.decoration)?.width, 1.0);
        expect(_extractShapeSide(heroBadge.decoration)?.color, t.sepStrong);
      }
    });

    testWidgets('three-tier fill alpha increases monotonically liquid < frosted < solid',
        (tester) async {
      final wellAlphas = <GrassBagGlassTier, double>{};
      final heroAlphas = <GrassBagGlassTier, double>{};
      for (final tier in GrassBagGlassTier.values) {
        _configureViewport(tester);
        // Active well
        {
          final ctrl = _R27StaticController(
            (s) => s.copyWith(
              glassTier: tier,
              connectionPhase: ConnectionPhase.connected,
              modelGroups: _r27ModelGroups,
              providerCredentials: _r27Providers,
              activeModelProvider: 'deepseek',
              activeModelId: 'deepseek-reasoner',
              modelName: 'DeepSeek Reasoner',
              modelShort: 'R1',
            ),
            glassTier: tier,
          );
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(
            _wrapR27TestApp(
              container: container,
              brightness: Brightness.dark,
              tier: tier,
              highContrast: false,
              child: const GrassBagGlassPage(
                child: Scaffold(
                  backgroundColor: Colors.transparent,
                  body: SingleChildScrollView(
                    padding: EdgeInsets.all(16),
                    child: DshModelConfigView(),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          final well = tester.widget<Container>(
            find
                .ancestor(
                  of: find.text('当前模型不支持调节思考深度'),
                  matching: find.byType(Container),
                )
                .first,
          );
          wellAlphas[tier] = _extractShapeFill(well.decoration)!.a;
        }
        // Hero badge
        {
          final ctrl = _R27StaticController(
            (s) => s.copyWith(
              glassTier: tier,
              connectionPhase: ConnectionPhase.disconnected,
              modelGroups: const [],
              providerCredentials: const [],
            ),
            glassTier: tier,
          );
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(
            _wrapR27TestApp(
              container: container,
              brightness: Brightness.dark,
              tier: tier,
              highContrast: false,
              child: const GrassBagGlassPage(
                child: Scaffold(
                  backgroundColor: Colors.transparent,
                  body: SingleChildScrollView(
                    padding: EdgeInsets.all(16),
                    child: DshModelConfigView(),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          final badge = tester.widget<Container>(
            find.byKey(const ValueKey('model-config-offline-hero-badge')),
          );
          heroAlphas[tier] = _extractShapeFill(badge.decoration)!.a;
        }
      }

      expect(wellAlphas[GrassBagGlassTier.liquid]!, lessThan(wellAlphas[GrassBagGlassTier.frosted]!));
      expect(wellAlphas[GrassBagGlassTier.frosted]!, lessThan(wellAlphas[GrassBagGlassTier.solid]!));
      expect(heroAlphas[GrassBagGlassTier.liquid]!, lessThan(heroAlphas[GrassBagGlassTier.frosted]!));
      expect(heroAlphas[GrassBagGlassTier.frosted]!, lessThan(heroAlphas[GrassBagGlassTier.solid]!));
    });
  });

  test('Static guards: zero unconditional 0.5px borders, zero nested Fresnel glass, zero boxShadow',
      () {
    for (final path in [
      'lib/ui/settings/app_update_sheet.dart',
      'lib/ui/settings/model_config_view.dart',
    ]) {
      final src = _resolveRepoFile(path).readAsStringSync();
      expect(
        RegExp(r'BorderSide\([^)]*width:\s*0\.5').hasMatch(src),
        isFalse,
        reason: '$path must not contain unconditional 0.5px BorderSide',
      );
      expect(
        src.contains('boxShadow:'),
        isFalse,
        reason: '$path must not add heavy boxShadow',
      );
      expect(
        src.contains('resolveAmbientGlassTier(context)'),
        isTrue,
        reason: '$path must adapt to resolveAmbientGlassTier(context)',
      );
    }

    final modelSrc = _resolveRepoFile('lib/ui/settings/model_config_view.dart').readAsStringSync();
    expect(RegExp(r'GrassBagFresnelGlassSurface\(').allMatches(modelSrc).length, 1);
    expect(modelSrc.contains('innerWell: true'), isFalse);
  });
}
