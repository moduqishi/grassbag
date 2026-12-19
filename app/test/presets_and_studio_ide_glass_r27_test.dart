import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/features/mini_app_studio_ide.dart';
import 'package:grassbag/ui/features/presets_manager_page.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

Future<void> _loadRealFontsIfAvailable() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;
  Future<void> tryLoad(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (f.existsSync()) {
        try {
          final bytes = await f.readAsBytes();
          loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
          added = true;
        } catch (_) {}
      }
    }
    if (added) {
      try {
        await loader.load();
      } catch (_) {}
    }
  }

  const cjk = [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ];
  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', cjk);
  await tryLoad('Hiragino Sans GB', cjk);
  await tryLoad('ArialUnicode', ['/System/Library/Fonts/Supplemental/Arial Unicode.ttf']);
  await tryLoad('FlutterTest', cjk);
  await tryLoad('Roboto', cjk);
  await tryLoad('SF Mono', ['/System/Library/Fonts/SFNSMono.ttf', ...cjk]);
  await tryLoad('monospace', ['/System/Library/Fonts/SFNSMono.ttf', ...cjk]);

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
              final ttf = '${pkgDir.path}/assets/CupertinoIcons.ttf';
              if (File(ttf).existsSync()) {
                await tryLoad('packages/cupertino_icons/CupertinoIcons', [ttf]);
                await tryLoad('CupertinoIcons', [ttf]);
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }
}

Future<void> _maybeSaveShot(
  WidgetTester tester,
  GlobalKey key,
  String filename,
) async {
  final dir = Platform.environment['GB_R27_SHOT_DIR'];
  if (dir == null || dir.trim().isEmpty) return;
  await tester.runAsync(() async {
    final boundary = key.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (bytes == null) return;
    final out = File('$dir/$filename');
    out.parent.createSync(recursive: true);
    await out.writeAsBytes(bytes.buffer.asUint8List());
  });
}

class _StaticPresetsController extends GrassBagController {
  _StaticPresetsController(
    GrassBagAppState Function(GrassBagAppState base) configure, {
    GrassBagGlassTier tier = GrassBagGlassTier.liquid,
    this.presetDetails = const {},
  }) : super() {
    setGlassTier(tier);
    state = configure(state);
  }

  final Map<String, PresetDetail> presetDetails;

  @override
  Future<void> refreshPresets({bool silent = true}) async {}

  @override
  Future<PresetDetail?> readPresetDetail(String presetId) async =>
      presetDetails[presetId];
}

void _configureViewport(
  WidgetTester tester,
  Size size, {
  FakeViewPadding padding = const FakeViewPadding(top: 44, bottom: 24),
}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.viewPadding = padding;
  tester.view.padding = padding;
  addTearDown(tester.view.reset);
}

Widget _wrapPage(
  Widget home, {
  required ProviderContainer container,
  required GlobalKey boundaryKey,
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
}) {
  final captureRealFonts = (Platform.environment['GB_R27_SHOT_DIR'] ?? '').isNotEmpty;
  final baseTheme = GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();
  final theme = captureRealFonts
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
          primaryTextTheme: baseTheme.primaryTextTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
        )
      : baseTheme;

  return UncontrolledProviderScope(
    container: container,
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: RepaintBoundary(
        key: boundaryKey,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: theme,
          builder: (context, child) {
            final mq = MediaQuery.of(context);
            Widget body = MediaQuery(
              data: mq.copyWith(highContrast: highContrast),
              child: GrassBagGlassTierScope(
                tier: tier,
                child: GlassAccessibilityScope(
                  child: GrassBagGlobalToastHost(
                    child: child ?? const SizedBox.shrink(),
                  ),
                ),
              ),
            );
            if (captureRealFonts) {
              body = DefaultTextStyle.merge(
                style: const TextStyle(
                  fontFamily: 'HiraginoSansGB',
                  fontFamilyFallback: ['SFPro', 'ArialUnicode'],
                ),
                child: body,
              );
            }
            return body;
          },
          home: home,
        ),
      ),
    ),
  );
}

List<PresetOption> _samplePresets() => const [
      PresetOption(
        id: 'lcs',
        name: '小码酱',
        desc: '纯提示词人设预设，擅长 Flutter 与系统架构',
        isDefault: true,
        source: 'local',
        managedByGrassbag: true,
        editable: true,
        removable: true,
        pendingRestart: true,
        pluginCount: 22,
        hasPersona: true,
      ),
      PresetOption(
        id: 'designer',
        name: '视觉设计师',
        desc: '聚焦 Apple iOS 27 液态玻璃与排版美学',
        source: 'local',
        managedByGrassbag: true,
        editable: true,
        removable: true,
        bundled: true,
        bundledRev: 2,
        pluginCount: 8,
        hasPersona: true,
      ),
      PresetOption(
        id: 'standard',
        name: '标准模式',
        desc: '官方默认全能力预设',
        source: 'builtin',
        pluginCount: 16,
      ),
      PresetOption(
        id: 'plugin-research',
        name: '深度研究扩展',
        desc: '包含多源检索与交叉验证插件包',
        source: 'plugin',
        pluginCount: 5,
      ),
      PresetOption(
        id: 'broken-one',
        name: '故障预设示例',
        desc: '依赖项异常状态回归检查',
        source: 'plugin',
        broken: 'missing dependency',
      ),
    ];

ShapeDecoration _shapeDecOf(WidgetTester tester, Finder containerFinder) {
  final container = tester.widget<Container>(containerFinder);
  expect(container.decoration, isA<ShapeDecoration>());
  return container.decoration! as ShapeDecoration;
}

BorderSide _sideOf(ShapeDecoration dec) {
  final shape = dec.shape;
  if (shape is StadiumBorder) return shape.side;
  if (shape is RoundedSuperellipseBorder) return shape.side;
  fail('Unexpected shape type: ${shape.runtimeType}');
}

Finder _ancestorContainerOfText(String label) => find
    .ancestor(
      of: find.text(label),
      matching: find.byType(Container),
    )
    .first;

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await _loadRealFontsIfAvailable();
  });

  group('R27-B2 PresetsManagerPage iOS 27 liquid glass', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

      testWidgets(
        'batch export pill, notice strip, action button, and tags drop 0.5px borders and adapt across 3 tiers ($mode)',
        (tester) async {
          _configureViewport(tester, const Size(390, 844));
          final fills = <GrassBagGlassTier, Map<String, Color?>>{};

          for (final tier in GrassBagGlassTier.values) {
            final ctrl = _StaticPresetsController(
              (base) => base.copyWith(
                glassTier: tier,
                connectionPhase: ConnectionPhase.connected,
                activePresetId: 'lcs',
                presets: _samplePresets(),
              ),
              tier: tier,
            );
            final container = ProviderContainer(
              overrides: [appProvider.overrideWith((_) => ctrl)],
            );
            addTearDown(container.dispose);

            final key = GlobalKey();
            await tester.pumpWidget(
              _wrapPage(
                const PresetsManagerPage(),
                container: container,
                boundaryKey: key,
                brightness: brightness,
                tier: tier,
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 300));
            expect(tester.takeException(), isNull);

            final exportDec = _shapeDecOf(
              tester,
              find.byKey(const ValueKey('presets-batch-export-pill')),
            );
            final noticeActionDec = _shapeDecOf(
              tester,
              _ancestorContainerOfText('立即重启'),
            );
            final noticeStripDec = _shapeDecOf(
              tester,
              find
                  .ancestor(
                    of: find.text('新导入或修改的预设待重启生效'),
                    matching: find.byType(Container),
                  )
                  .first,
            );
            final defaultTagDec = _shapeDecOf(tester, _ancestorContainerOfText('默认'));
            final builtInTagDec = _shapeDecOf(tester, _ancestorContainerOfText('内置'));
            final pluginTagDec = _shapeDecOf(
              tester,
              _ancestorContainerOfText('插件').first,
            );
            final restartTagDec = _shapeDecOf(tester, _ancestorContainerOfText('待重启'));
            final brokenTagDec = _shapeDecOf(tester, _ancestorContainerOfText('异常'));

            for (final dec in [
              exportDec,
              noticeStripDec,
              noticeActionDec,
              defaultTagDec,
              builtInTagDec,
              pluginTagDec,
              restartTagDec,
              brokenTagDec,
            ]) {
              expect(_sideOf(dec), BorderSide.none);
            }

            fills[tier] = {
              'export': exportDec.color,
              'noticeStrip': noticeStripDec.color,
              'noticeAction': noticeActionDec.color,
              'tag': defaultTagDec.color,
            };

            if (tier == GrassBagGlassTier.liquid) {
              await _maybeSaveShot(tester, key, 'after_presets_$mode.png');
            }
          }

          // All 3 ambient glass tiers produce distinct soft fills.
          for (final slot in ['export', 'noticeStrip', 'noticeAction', 'tag']) {
            expect(
              fills[GrassBagGlassTier.liquid]![slot],
              isNot(equals(fills[GrassBagGlassTier.frosted]![slot])),
              reason: '$slot liquid vs frosted should differ in $mode',
            );
            expect(
              fills[GrassBagGlassTier.frosted]![slot],
              isNot(equals(fills[GrassBagGlassTier.solid]![slot])),
              reason: '$slot frosted vs solid should differ in $mode',
            );
          }

          // High contrast restores crisp 1.0px t.sepStrong outlines.
          final hcCtrl = _StaticPresetsController(
            (base) => base.copyWith(
              glassTier: GrassBagGlassTier.solid,
              connectionPhase: ConnectionPhase.connected,
              activePresetId: 'lcs',
              presets: _samplePresets(),
            ),
            tier: GrassBagGlassTier.solid,
          );
          final hcContainer = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => hcCtrl)],
          );
          addTearDown(hcContainer.dispose);

          final hcKey = GlobalKey();
          await tester.pumpWidget(
            _wrapPage(
              const PresetsManagerPage(),
              container: hcContainer,
              boundaryKey: hcKey,
              brightness: brightness,
              tier: GrassBagGlassTier.solid,
              highContrast: true,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          final expectedSide = BorderSide(color: tokens.sepStrong, width: 1.0);
          for (final finder in [
            find.byKey(const ValueKey('presets-batch-export-pill')),
            _ancestorContainerOfText('立即重启'),
            find
                .ancestor(
                  of: find.text('新导入或修改的预设待重启生效'),
                  matching: find.byType(Container),
                )
                .first,
            _ancestorContainerOfText('默认'),
            _ancestorContainerOfText('内置'),
            _ancestorContainerOfText('待重启'),
            _ancestorContainerOfText('异常'),
          ]) {
            expect(_sideOf(_shapeDecOf(tester, finder)), expectedSide);
          }
        },
      );
    }

    testWidgets(
      'preset detail sheet module chips are borderless by default and show 1.0px sepStrong in high contrast',
      (tester) async {
        _configureViewport(tester, const Size(430, 900));
        final preset = _samplePresets().first;
        final detail = PresetDetail(
          id: preset.id,
          name: preset.name,
          desc: preset.desc,
          source: preset.source,
          personaPrefix: 'You are a helpful Flutter engineer.',
          rawPatchYaml: 'id: lcs\nname: 小码酱\n',
          plugins: const [
            PresetPluginRef(id: 'search-web', name: '联网检索', disabled: false),
            PresetPluginRef(id: 'legacy-tool', name: '旧版工具', disabled: true),
          ],
        );
        for (final highContrast in [false, true]) {
          final tier = highContrast ? GrassBagGlassTier.solid : GrassBagGlassTier.liquid;
          final ctrl = _StaticPresetsController(
            (base) => base.copyWith(
              glassTier: tier,
              connectionPhase: ConnectionPhase.connected,
              activePresetId: 'lcs',
              presets: [preset],
            ),
            tier: tier,
            presetDetails: {preset.id: detail},
          );
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          addTearDown(container.dispose);

          final key = GlobalKey();
          await tester.pumpWidget(
            _wrapPage(
              const PresetsManagerPage(),
              container: container,
              boundaryKey: key,
              brightness: Brightness.dark,
              tier: tier,
              highContrast: highContrast,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          await tester.tap(find.text('小码酱'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 400));

          final activeChip = _shapeDecOf(
            tester,
            find.byKey(const ValueKey('preset-detail-plugin-chip-search-web')),
          );
          final disabledChip = _shapeDecOf(
            tester,
            find.byKey(const ValueKey('preset-detail-plugin-chip-legacy-tool')),
          );
          expect(activeChip.shape, isA<StadiumBorder>());
          expect(disabledChip.shape, isA<StadiumBorder>());
          final expected = highContrast
              ? BorderSide(
                  color: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).sepStrong,
                  width: 1.0,
                )
              : BorderSide.none;
          expect(_sideOf(activeChip), expected);
          expect(_sideOf(disabledChip), expected);
        }
      },
    );
  });

  group('R27-B2 MiniAppStudioIdePage iOS 27 liquid glass', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

      testWidgets(
        'mobile preview frame, icon badge, active tab, quick symbol chip, and language badge align to 3 tiers without shadows or hard borders ($mode)',
        (tester) async {
          _configureViewport(
            tester,
            const Size(1480, 820),
            padding: const FakeViewPadding(top: 12, bottom: 12),
          );
          final starter = createBlankScriptingTemplate();
          final fills = <GrassBagGlassTier, Map<String, Color?>>{};

          for (final tier in GrassBagGlassTier.values) {
            final ctrl = GrassBagController();
            ctrl.setGlassTier(tier);
            final container = ProviderContainer(
              overrides: [appProvider.overrideWith((_) => ctrl)],
            );
            addTearDown(container.dispose);

            final key = GlobalKey();
            await tester.pumpWidget(
              _wrapPage(
                MiniAppStudioIdePage(initialPackage: starter),
                container: container,
                boundaryKey: key,
                brightness: brightness,
                tier: tier,
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 400));
            expect(tester.takeException(), isNull);

            final frameFinder = find.byKey(const ValueKey('studio-ide-mobile-preview-frame'));
            expect(frameFinder, findsOneWidget);
            final frameContainer = tester.widget<Container>(frameFinder);
            expect(frameContainer.decoration, isNull);

            if (tier == GrassBagGlassTier.solid) {
              expect(frameContainer.child, isA<Container>());
              final solidContainer = frameContainer.child! as Container;
              final solidDec = solidContainer.decoration as ShapeDecoration;
              expect(solidDec.shadows, anyOf(isNull, isEmpty));
              expect(solidDec.color, tokens.cardSolid);
              expect(solidContainer.foregroundDecoration, isNull);
            } else {
              expect(frameContainer.child, isA<GrassBagFresnelGlassSurface>());
              final fresnel = frameContainer.child! as GrassBagFresnelGlassSurface;
              expect(fresnel.borderRadius, 30);
              expect(fresnel.elevated, isFalse);
              expect(fresnel.paintTopSheen, isFalse);
              fills[tier] = {
                ...?fills[tier],
                'frame': fresnel.tintColor,
              };
            }

            // Active tab, quick symbol chip, language badge: borderless & tier-adaptive.
            final tabDec = _shapeDecOf(
              tester,
              find.byKey(const ValueKey('studio-ide-active-tab')),
            );
            final symDec = _shapeDecOf(
              tester,
              find.byKey(const ValueKey('studio-ide-quick-symbol-chip-0')),
            );
            final langDec = _shapeDecOf(
              tester,
              find.byKey(const ValueKey('studio-ide-language-badge')),
            );

            for (final dec in [tabDec, symDec, langDec]) {
              expect(_sideOf(dec), BorderSide.none);
              expect(dec.shadows, anyOf(isNull, isEmpty));
            }

            fills[tier] = {
              ...?fills[tier],
              'tab': tabDec.color,
              'sym': symDec.color,
              'lang': langDec.color,
            };

            // Verify no 0.5px borders remain on _IdeFrostedBadge inside the IDE.
            final topBadge = find
                .ancestor(
                  of: find.byIcon(
                    GrassBagUiAdapter.resolveIcon(
                      starter.icon,
                      fallback: Icons.extension,
                    ),
                  ),
                  matching: find.byType(Container),
                )
                .first;
            if (topBadge.evaluate().isNotEmpty) {
              final badgeWidget = tester.widget<Container>(topBadge);
              if (badgeWidget.decoration is ShapeDecoration) {
                expect(_sideOf(badgeWidget.decoration! as ShapeDecoration), BorderSide.none);
              }
            }

            if (tier == GrassBagGlassTier.liquid) {
              await _maybeSaveShot(tester, key, 'after_studio_ide_desktop_$mode.png');
            }
          }

          expect(
            fills[GrassBagGlassTier.liquid]!['frame'],
            isNot(equals(fills[GrassBagGlassTier.frosted]!['frame'])),
          );
          for (final slot in ['tab', 'sym', 'lang']) {
            expect(
              fills[GrassBagGlassTier.liquid]![slot],
              isNot(equals(fills[GrassBagGlassTier.frosted]![slot])),
            );
            expect(
              fills[GrassBagGlassTier.frosted]![slot],
              isNot(equals(fills[GrassBagGlassTier.solid]![slot])),
            );
          }

          // High contrast restores 1.0px t.sepStrong outlines on preview frame and chips.
          final hcCtrl = GrassBagController();
          hcCtrl.setGlassTier(GrassBagGlassTier.solid);
          final hcContainer = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => hcCtrl)],
          );
          addTearDown(hcContainer.dispose);

          final hcKey = GlobalKey();
          await tester.pumpWidget(
            _wrapPage(
              MiniAppStudioIdePage(initialPackage: starter),
              container: hcContainer,
              boundaryKey: hcKey,
              brightness: brightness,
              tier: GrassBagGlassTier.solid,
              highContrast: true,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));

          final expectedSide = BorderSide(color: tokens.sepStrong, width: 1.0);
          final hcFrame = find.byKey(const ValueKey('studio-ide-mobile-preview-frame'));
          final hcFrameContainer = tester.widget<Container>(
            find.descendant(of: hcFrame, matching: find.byType(Container)).first,
          );
          expect(hcFrameContainer.foregroundDecoration, isA<ShapeDecoration>());
          expect(_sideOf(hcFrameContainer.foregroundDecoration! as ShapeDecoration), expectedSide);
          expect(
            _sideOf(_shapeDecOf(tester, find.byKey(const ValueKey('studio-ide-active-tab')))),
            expectedSide,
          );
          expect(
            _sideOf(
              _shapeDecOf(tester, find.byKey(const ValueKey('studio-ide-quick-symbol-chip-0'))),
            ),
            expectedSide,
          );
          expect(
            _sideOf(_shapeDecOf(tester, find.byKey(const ValueKey('studio-ide-language-badge')))),
            expectedSide,
          );
        },
      );
    }
  });
}
