import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/all_features_page.dart';
import 'package:grassbag/ui/features/sdui_extensions_page.dart';
import 'package:grassbag/ui/sdui/sdui_renderer.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _R28StaticController extends GrassBagController {
  _R28StaticController(
    GrassBagAppState Function(GrassBagAppState base) configure, {
    GrassBagGlassTier glassTier = GrassBagGlassTier.liquid,
  }) {
    state = configure(state.copyWith(glassTier: glassTier));
  }

  @override
  Future<void> refreshSduiSurfaces({bool silent = false}) async {}

  @override
  Future<SduiView> loadSduiView(String viewId) async =>
      SduiView(viewId: viewId, title: '', root: const {});
}

void _configureViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
  tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
  addTearDown(tester.view.reset);
}

Widget _wrapR28App({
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

_R28StaticController _makeFeaturesController(GrassBagGlassTier tier) {
  return _R28StaticController(
    (s) => s.copyWith(
      glassTier: tier,
      connectionPhase: ConnectionPhase.connected,
      workspaceDiffs: const [
        WorkspaceDiffRecord(
          path: 'a.dart',
          summary: '精修液态玻璃',
          added: 4,
          removed: 1,
          unifiedDiff: '',
        ),
      ],
      plugins: const [
        PluginItem(
          id: 'pl1',
          name: '诊断插件',
          desc: '诊断',
          version: '1.0',
          enabled: true,
          installed: true,
        ),
      ],
      presets: const [
        PresetOption(
          id: 'p1',
          name: '精修助手',
          desc: 'UI 精修',
          isDefault: true,
          source: 'local',
          managedByGrassbag: true,
          editable: true,
          removable: true,
          pluginCount: 2,
          hasPersona: true,
        ),
      ],
      schedules: const [
        ScheduleTaskRecord(
          id: 'sc1',
          name: '巡检',
          cronExpr: '0 * * * *',
          humanSchedule: '每小时',
          timezone: 'Asia/Shanghai',
          prompt: 'check',
          enabled: true,
        ),
      ],
      jobs: const [
        BackgroundJobRecord(
          id: 'j1',
          command: 'flutter test',
          cwd: '/workspace/app',
          status: 'running',
          startedAtLabel: '22:00',
          outputLines: ['ok'],
        ),
      ],
      subagents: const [
        SubagentItem(
          id: 'sa1',
          name: '研究代理',
          role: '调研',
          status: 'running',
          taskSummary: '核查三档材质',
          model: 'Pro',
          durationLabel: '10s',
        ),
      ],
      sduiSurfaces: const [
        SduiSurfaceMeta(id: 'host-diagnostics', title: '主机诊断', subtitle: '概览'),
      ],
      liveCapabilities: Capabilities.fromJson(const {
        'bridgeVersion': '1.0',
        'domains': {
          'plugins': {'ok': true},
          'schedule': {'ok': true},
          'jobs': {'ok': true},
          'subagents': {'ok': false, 'reason': 'unsupported'},
          'sdui': {'ok': true},
        },
      }),
    ),
    glassTier: tier,
  );
}

Map<String, dynamic> _sampleSduiTree() => const {
      'type': 'column',
      'gap': 12,
      'children': [
        {
          'type': 'card',
          'title': '主机运行诊断',
          'subtitle': 'realtime · node-01.lan',
          'children': [
            {
              'type': 'row',
              'gap': 10,
              'children': [
                {'type': 'metric', 'label': 'CPU 负载', 'value': '28%', 'tone': 'ok'},
                {'type': 'metric', 'label': '内存占用', 'value': '6.4 GB', 'tone': 'accent'},
              ],
            },
            {
              'type': 'kv_list',
              'items': [
                {'key': '内核版本', 'value': 'gbridge 2.4.0'},
                {'key': '响应延迟', 'value': '14 ms'},
              ],
            },
            {
              'type': 'badge',
              'label': '运行正常',
              'tone': 'ok',
            },
          ],
        },
        {
          'type': 'table',
          'columns': ['服务', '状态', '延迟'],
          'rows': [
            ['gateway', '在线', '12ms'],
            ['sdui-hub', '在线', '9ms'],
          ],
        },
        {
          'type': 'chart',
          'chartType': 'bar',
          'series': [
            {
              'name': '请求量',
              'points': [
                {'x': '10:00', 'y': 22},
                {'x': '11:00', 'y': 41},
              ],
            },
          ],
        },
        {
          'type': 'code_diff',
          'path': 'ui/sdui_renderer.dart',
          'diff': '@@ -1,2 +1,2 @@\n-old\n+new',
        },
      ],
    };

void main() {
  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
  });

  group('R28-B2 AllFeaturesPage three-tier glass & highContrast matrix', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      for (final tier in GrassBagGlassTier.values) {
        testWidgets(
            'status pills & cards adapt cleanly in ${brightness.name} / ${tier.name}',
            (tester) async {
          _configureViewport(tester);
          final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
          final ctrl = _makeFeaturesController(tier);
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(
            _wrapR28App(
              container: container,
              brightness: brightness,
              tier: tier,
              highContrast: false,
              child: AllFeaturesPage(
                onOpenTerminal: () {},
                onOpenSessionDetail: () {},
                onOpenHosts: () {},
                onOpenPlugins: () {},
                onOpenPhoneControl: () {},
                onOpenWebUi: () {},
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 220));
          expect(tester.takeException(), isNull);

          // Check accent status pill ("1 改动") and neutral pill ("不可用").
          for (final label in ['1 改动', '不可用']) {
            final pillContainer = tester.widget<Container>(
              find
                  .ancestor(
                    of: find.text(label),
                    matching: find.byType(Container),
                  )
                  .first,
            );
            final side = _extractShapeSide(pillContainer.decoration);
            if (tier == GrassBagGlassTier.solid) {
              expect(side?.width, 0.65,
                  reason: '$label must keep 0.65px crisp rim in solid');
              if (label == '不可用') {
                expect(side?.color, t.sep);
              }
            } else {
              expect(side, BorderSide.none,
                  reason: '$label must be borderless in ${tier.name}');
            }
          }
        });
      }

      testWidgets('highContrast restores 1.0px t.sepStrong outlines (${brightness.name})',
          (tester) async {
        _configureViewport(tester);
        final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
        final ctrl = _makeFeaturesController(GrassBagGlassTier.frosted);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapR28App(
            container: container,
            brightness: brightness,
            tier: GrassBagGlassTier.frosted,
            highContrast: true,
            child: AllFeaturesPage(
              onOpenTerminal: () {},
              onOpenSessionDetail: () {},
              onOpenHosts: () {},
              onOpenPlugins: () {},
              onOpenPhoneControl: () {},
              onOpenWebUi: () {},
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(tester.takeException(), isNull);

        for (final label in ['1 改动', '不可用']) {
          final pillContainer = tester.widget<Container>(
            find
                .ancestor(
                  of: find.text(label),
                  matching: find.byType(Container),
                )
                .first,
          );
          final side = _extractShapeSide(pillContainer.decoration);
          expect(side?.width, 1.0);
          expect(side?.color, t.sepStrong);
        }

        // Outer glass card uses high-contrast 1.0px sepStrong border.
        final cardBox = tester.widget<DecoratedBox>(
          find.byWidgetPredicate(
            (w) =>
                w is DecoratedBox &&
                w.decoration is ShapeDecoration &&
                (w.decoration as ShapeDecoration).shape is RoundedSuperellipseBorder &&
                _extractShapeSide(w.decoration)?.width == 1.0 &&
                _extractShapeSide(w.decoration)?.color == t.sepStrong,
          ).first,
        );
        expect(_extractShapeSide(cardBox.decoration)?.width, 1.0);
      });

      testWidgets('fill alpha increases monotonically liquid < frosted < solid (${brightness.name})',
          (tester) async {
        final pillAlphas = <GrassBagGlassTier, double>{};
        final cardAlphas = <GrassBagGlassTier, double>{};
        for (final tier in GrassBagGlassTier.values) {
          _configureViewport(tester);
          final ctrl = _makeFeaturesController(tier);
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(
            _wrapR28App(
              container: container,
              brightness: brightness,
              tier: tier,
              highContrast: false,
              child: AllFeaturesPage(
                onOpenTerminal: () {},
                onOpenSessionDetail: () {},
                onOpenHosts: () {},
                onOpenPlugins: () {},
                onOpenPhoneControl: () {},
                onOpenWebUi: () {},
              ),
            ),
          );
          await tester.pump();
          final pill = tester.widget<Container>(
            find
                .ancestor(
                  of: find.text('不可用'),
                  matching: find.byType(Container),
                )
                .first,
          );
          pillAlphas[tier] = _extractShapeFill(pill.decoration)!.a;

          final cardSurface = tester.widget<GrassBagFresnelGlassSurface>(
            find.byType(GrassBagFresnelGlassSurface).first,
          );
          cardAlphas[tier] = cardSurface.tintColor!.a;
        }
        expect(pillAlphas[GrassBagGlassTier.liquid]!,
            lessThan(pillAlphas[GrassBagGlassTier.frosted]!));
        expect(pillAlphas[GrassBagGlassTier.frosted]!,
            lessThan(pillAlphas[GrassBagGlassTier.solid]!));

        expect(cardAlphas[GrassBagGlassTier.liquid]!,
            lessThan(cardAlphas[GrassBagGlassTier.frosted]!));
        expect(cardAlphas[GrassBagGlassTier.frosted]!,
            lessThan(cardAlphas[GrassBagGlassTier.solid]!));
      });
    }
  });

  group('R28-B2 SduiExtensionsPage empty-hero badge matrix', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      for (final tier in GrassBagGlassTier.values) {
        testWidgets(
            'empty hero badge borders and tiers in ${brightness.name} / ${tier.name}',
            (tester) async {
          _configureViewport(tester);
          final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
          final ctrl = _R28StaticController(
            (s) => s.copyWith(
              glassTier: tier,
              connectionPhase: ConnectionPhase.connected,
              sduiSurfaces: const [],
            ),
            glassTier: tier,
          );
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(
            _wrapR28App(
              container: container,
              brightness: brightness,
              tier: tier,
              highContrast: false,
              child: const SduiExtensionsPage(),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 220));
          expect(tester.takeException(), isNull);

          final badge = tester.widget<Container>(
            find.byKey(const ValueKey('sdui-empty-hero-badge')),
          );
          final side = _extractShapeSide(badge.decoration);
          if (tier == GrassBagGlassTier.solid) {
            expect(side?.width, 0.65);
            expect(side?.color, t.sep);
          } else {
            expect(side, BorderSide.none);
          }
        });
      }

      testWidgets('empty hero badge highContrast restores 1.0px sepStrong (${brightness.name})',
          (tester) async {
        _configureViewport(tester);
        final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
        final ctrl = _R28StaticController(
          (s) => s.copyWith(
            glassTier: GrassBagGlassTier.liquid,
            connectionPhase: ConnectionPhase.connected,
            sduiSurfaces: const [],
          ),
          glassTier: GrassBagGlassTier.liquid,
        );
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapR28App(
            container: container,
            brightness: brightness,
            tier: GrassBagGlassTier.liquid,
            highContrast: true,
            child: const SduiExtensionsPage(),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));

        final badge = tester.widget<Container>(
          find.byKey(const ValueKey('sdui-empty-hero-badge')),
        );
        final side = _extractShapeSide(badge.decoration);
        expect(side?.width, 1.0);
        expect(side?.color, t.sepStrong);
      });

      testWidgets('empty hero badge alpha liquid < frosted < solid (${brightness.name})',
          (tester) async {
        final alphas = <GrassBagGlassTier, double>{};
        for (final tier in GrassBagGlassTier.values) {
          _configureViewport(tester);
          final ctrl = _R28StaticController(
            (s) => s.copyWith(
              glassTier: tier,
              connectionPhase: ConnectionPhase.connected,
              sduiSurfaces: const [],
            ),
            glassTier: tier,
          );
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(
            _wrapR28App(
              container: container,
              brightness: brightness,
              tier: tier,
              highContrast: false,
              child: const SduiExtensionsPage(),
            ),
          );
          await tester.pump();
          final badge = tester.widget<Container>(
            find.byKey(const ValueKey('sdui-empty-hero-badge')),
          );
          alphas[tier] = _extractShapeFill(badge.decoration)!.a;
        }
        expect(alphas[GrassBagGlassTier.liquid]!,
            lessThan(alphas[GrassBagGlassTier.frosted]!));
        expect(alphas[GrassBagGlassTier.frosted]!,
            lessThan(alphas[GrassBagGlassTier.solid]!));
      });
    }
  });

  group('R28-B2 SduiNodeRenderer cards, badges, dividers & code_diff matrix', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      for (final tier in GrassBagGlassTier.values) {
        testWidgets(
            'cards, badges, dividers & code_diff adapt cleanly in ${brightness.name} / ${tier.name}',
            (tester) async {
          _configureViewport(tester);
          final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
          final ctrl = _R28StaticController((s) => s, glassTier: tier);
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(
            _wrapR28App(
              container: container,
              brightness: brightness,
              tier: tier,
              highContrast: false,
              child: Scaffold(
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: SduiNodeRenderer(
                    node: _sampleSduiTree(),
                    tier: tier,
                    onAction: (_, __) => null,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);

          // Badge pill ("运行正常")
          final badge = tester.widget<Container>(
            find
                .ancestor(
                  of: find.text('运行正常'),
                  matching: find.byType(Container),
                )
                .first,
          );
          final badgeSide = _extractShapeSide(badge.decoration);
          if (tier == GrassBagGlassTier.solid) {
            expect(badgeSide?.width, 0.65);
          } else {
            expect(badgeSide, BorderSide.none);
          }

          // Top-level SDUI card + nested metric well both obey tier border policy.
          final superellipseBoxes = tester.widgetList<DecoratedBox>(
            find.byWidgetPredicate(
              (w) =>
                  w is DecoratedBox &&
                  w.decoration is ShapeDecoration &&
                  (w.decoration as ShapeDecoration).shape is RoundedSuperellipseBorder,
            ),
          );
          expect(superellipseBoxes, isNotEmpty);
          for (final box in superellipseBoxes) {
            final side = _extractShapeSide(box.decoration);
            if (tier == GrassBagGlassTier.solid) {
              expect(side?.width, 0.65);
              expect(side?.color, t.sep);
            } else {
              expect(side, BorderSide.none,
                  reason: 'SDUI cards/wells must be borderless in ${tier.name}');
            }
          }

          // Unified dividers in kv_list and table.
          final dividers = tester.widgetList<Divider>(find.byType(Divider)).toList();
          expect(dividers.length, greaterThanOrEqualTo(3));
          for (final d in dividers) {
            if (tier == GrassBagGlassTier.solid) {
              expect(d.thickness, 0.65);
              expect(d.color, t.sep);
            } else {
              expect(d.thickness, 0.5);
              final expectedAlpha =
                  t.sep.a * (tier == GrassBagGlassTier.liquid ? 0.64 : 0.84);
              expect(d.color!.a, closeTo(expectedAlpha, 0.005));
            }
          }

          // code_diff copy pill is borderless in liquid/frosted and crisp in solid.
          final copyPill = tester.widget<Container>(
            find
                .ancestor(
                  of: find.text('复制'),
                  matching: find.byType(Container),
                )
                .first,
          );
          final copySide = _extractShapeSide(copyPill.decoration);
          if (tier == GrassBagGlassTier.solid) {
            expect(copySide?.width, 0.65);
          } else {
            expect(copySide, BorderSide.none);
          }
        });
      }

      testWidgets('highContrast restores 1.0px sepStrong on SDUI cards, badges & dividers (${brightness.name})',
          (tester) async {
        _configureViewport(tester);
        final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
        final ctrl = _R28StaticController((s) => s, glassTier: GrassBagGlassTier.liquid);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        addTearDown(container.dispose);

        await tester.pumpWidget(
          _wrapR28App(
            container: container,
            brightness: brightness,
            tier: GrassBagGlassTier.liquid,
            highContrast: true,
            child: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: SduiNodeRenderer(
                  node: _sampleSduiTree(),
                  tier: GrassBagGlassTier.liquid,
                  onAction: (_, __) => null,
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);

        for (final d in tester.widgetList<Divider>(find.byType(Divider))) {
          expect(d.thickness, 1.0);
          expect(d.color, t.sepStrong);
        }

        final badge = tester.widget<Container>(
          find
              .ancestor(
                of: find.text('运行正常'),
                matching: find.byType(Container),
              )
              .first,
        );
        expect(_extractShapeSide(badge.decoration)?.width, 1.0);
        expect(_extractShapeSide(badge.decoration)?.color, t.sepStrong);

        final cardBoxes = tester.widgetList<DecoratedBox>(
          find.byWidgetPredicate(
            (w) =>
                w is DecoratedBox &&
                w.decoration is ShapeDecoration &&
                (w.decoration as ShapeDecoration).shape is RoundedSuperellipseBorder,
          ),
        );
        expect(cardBoxes, isNotEmpty);
        for (final box in cardBoxes) {
          expect(_extractShapeSide(box.decoration)?.width, 1.0);
          expect(_extractShapeSide(box.decoration)?.color, t.sepStrong);
        }
      });

      testWidgets('SDUI card & divider opacity curve liquid < frosted < solid (${brightness.name})',
          (tester) async {
        final dividerAlphas = <GrassBagGlassTier, double>{};
        final cardAlphas = <GrassBagGlassTier, double>{};
        final badgeAlphas = <GrassBagGlassTier, double>{};
        for (final tier in GrassBagGlassTier.values) {
          _configureViewport(tester);
          final ctrl = _R28StaticController((s) => s, glassTier: tier);
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          addTearDown(container.dispose);

          await tester.pumpWidget(
            _wrapR28App(
              container: container,
              brightness: brightness,
              tier: tier,
              highContrast: false,
              child: Scaffold(
                body: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: SduiNodeRenderer(
                    node: _sampleSduiTree(),
                    tier: tier,
                    onAction: (_, __) => null,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          dividerAlphas[tier] =
              tester.widget<Divider>(find.byType(Divider).first).color!.a;
          final badge = tester.widget<Container>(
            find
                .ancestor(
                  of: find.text('运行正常'),
                  matching: find.byType(Container),
                )
                .first,
          );
          badgeAlphas[tier] = _extractShapeFill(badge.decoration)!.a;
          final outerCard = tester.widget<DecoratedBox>(
            find
                .byWidgetPredicate(
                  (w) =>
                      w is DecoratedBox &&
                      w.decoration is ShapeDecoration &&
                      (w.decoration as ShapeDecoration).shape is RoundedSuperellipseBorder,
                )
                .first,
          );
          cardAlphas[tier] = _extractShapeFill(outerCard.decoration)!.a;
        }
        expect(dividerAlphas[GrassBagGlassTier.liquid]!,
            lessThan(dividerAlphas[GrassBagGlassTier.frosted]!));
        expect(dividerAlphas[GrassBagGlassTier.frosted]!,
            lessThan(dividerAlphas[GrassBagGlassTier.solid]!));

        expect(badgeAlphas[GrassBagGlassTier.liquid]!,
            lessThan(badgeAlphas[GrassBagGlassTier.frosted]!));
        expect(badgeAlphas[GrassBagGlassTier.frosted]!,
            lessThan(badgeAlphas[GrassBagGlassTier.solid]!));

        expect(cardAlphas[GrassBagGlassTier.liquid]!,
            lessThan(cardAlphas[GrassBagGlassTier.frosted]!));
        expect(cardAlphas[GrassBagGlassTier.frosted]!,
            lessThan(cardAlphas[GrassBagGlassTier.solid]!));
      });
    }
  });
}
