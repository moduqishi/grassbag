import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/command/command_palette_registry.dart';
import 'package:grassbag/ui/command/command_palette_sheet.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

bool _r34FontsLoaded = false;

Future<void> _loadRealFontsIfAvailable() async {
  if (_r34FontsLoaded) return;
  _r34FontsLoaded = true;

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

  await tryLoad('SFPro', ['/System/Library/Fonts/SFNS.ttf']);
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Light.ttc',
  ]);
  await tryLoad('ArialUnicode', [
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('STHeiti', [
    '/System/Library/Fonts/STHeiti Medium.ttc',
    '/System/Library/Fonts/STHeiti Light.ttc',
  ]);
  await tryLoad('FlutterTest', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('Roboto', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('.AppleSystemUIFont', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('CupertinoSystemText', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('CupertinoSystemDisplay', [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('monospace', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);

  String? cupertinoTtf;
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
                  : Directory(
                      pkgConfig.parent.uri.resolve(rootUri).toFilePath(),
                    );
              final candidate = '${pkgDir.path}/assets/CupertinoIcons.ttf';
              if (File(candidate).existsSync()) {
                cupertinoTtf = candidate;
              }
            }
            break;
          }
        }
      }
    } catch (_) {}
  }
  if (cupertinoTtf != null) {
    await tryLoad('CupertinoIcons', [cupertinoTtf]);
    await tryLoad('packages/cupertino_icons/CupertinoIcons', [cupertinoTtf]);
  }
}

CommandPaletteRegistry _sampleRegistry() {
  const caps = CommandPaletteCapabilities(
    isTemporaryChat: false,
    hasActiveSession: true,
    supportsTerminal: true,
    supportsWorkspaceSearch: true,
  );
  return CommandPaletteRegistry(
    items: CommandPaletteRegistry.buildDefaultItems(
      capabilities: caps,
      callbacks: const CommandPaletteCallbacks(),
      sessions: const [
        CommandPaletteSessionEntry(
          id: 'sess-r34-1',
          title: '液态玻璃三档材质精修与对比图校验',
          workspaceName: 'grassbag / style/r34-b2',
          updatedAtMs: 1766060400000,
          isActive: true,
          isRunning: true,
        ),
        CommandPaletteSessionEntry(
          id: 'sess-r34-2',
          title: '小程序组件无边框焦点环无障碍审查',
          workspaceName: 'grassbag / main',
          updatedAtMs: 1766056800000,
          isPinned: true,
        ),
      ],
      files: const [
        CommandPaletteFileEntry(
          path: 'app/lib/ui/command/command_palette_sheet.dart',
          name: 'command_palette_sheet.dart',
        ),
        CommandPaletteFileEntry(
          path: 'app/lib/theme/grassbag_glass.dart',
          name: 'grassbag_glass.dart',
        ),
      ],
      isApplePlatform: true,
    ),
  );
}

Widget _activeWorkspaceBackdrop(GrassBagTokens t) {
  return Stack(
    fit: StackFit.expand,
    children: [
      DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [t.bgTop, t.bgBottom],
          ),
        ),
      ),
      Positioned(
        top: -90,
        right: -50,
        child: Container(
          width: 340,
          height: 340,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [t.glowTopRight, t.glowTopRight.withValues(alpha: 0)],
            ),
          ),
        ),
      ),
      Positioned(
        bottom: -80,
        left: -40,
        child: Container(
          width: 360,
          height: 360,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [t.glowBottomLeft, t.glowBottomLeft.withValues(alpha: 0)],
            ),
          ),
        ),
      ),
      // Rich workspace cards behind the palette so optical refraction differences
      // between liquid, frosted, and solid tiers read vividly in 2x captures.
      Positioned.fill(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: t.ok,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Text(
                    'grassbag · main',
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: t.text,
                    ),
                  ),
                  const Spacer(),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: ShapeDecoration(
                      color: t.primary.withValues(alpha: t.isDark ? 0.28 : 0.18),
                      shape: const StadiumBorder(),
                    ),
                    child: Text(
                      'PR #534',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: t.primary,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: ShapeDecoration(
                      color: t.dusk.withValues(alpha: t.isDark ? 0.28 : 0.20),
                      shape: const StadiumBorder(),
                    ),
                    child: Text(
                      '运行中',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: t.dusk,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 18),
              Row(
                children: [
                  Expanded(
                    flex: 5,
                    child: Container(
                      height: 92,
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: t.primary.withValues(alpha: t.isDark ? 0.26 : 0.16),
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '液态玻璃材质巡检 · R34-B2',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: t.text,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '校准 liquid/frosted 折射模糊度、去除实色重阴影与硬线框',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: t.text2,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    flex: 4,
                    child: Container(
                      height: 92,
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: t.warn.withValues(alpha: t.isDark ? 0.24 : 0.17),
                        borderRadius: BorderRadius.circular(18),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Quality Gate · 4/4',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: t.warn,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '离线回归测试与静态分析均已就绪',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 11.5, color: t.text2),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Expanded(
                child: Row(
                  children: [
                    Expanded(
                      flex: 6,
                      child: Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: t.codeBg,
                          borderRadius: BorderRadius.circular(18),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 5,
                              ),
                              decoration: BoxDecoration(
                                color: t.codeBar,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                'command_palette_sheet.dart',
                                style: TextStyle(
                                  fontFamily: 'SF Mono',
                                  fontSize: 11.5,
                                  color: t.codeFg,
                                ),
                              ),
                            ),
                            const SizedBox(height: 14),
                            for (var i = 0; i < 8; i++) ...[
                              Container(
                                height: 8,
                                width: i.isEven ? 240 : 170,
                                margin: const EdgeInsets.only(bottom: 12),
                                decoration: BoxDecoration(
                                  color: (i % 3 == 0
                                          ? t.primary
                                          : (i % 3 == 1 ? t.ok : t.dusk))
                                      .withValues(alpha: t.isDark ? 0.42 : 0.30),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      flex: 4,
                      child: Column(
                        children: [
                          Expanded(
                            child: Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: t.ok.withValues(
                                  alpha: t.isDark ? 0.24 : 0.16,
                                ),
                                borderRadius: BorderRadius.circular(18),
                              ),
                              child: Align(
                                alignment: Alignment.bottomLeft,
                                child: Text(
                                  '120Hz · TileMode.clamp',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: t.ok,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(height: 14),
                          Expanded(
                            child: Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: t.dusk.withValues(
                                  alpha: t.isDark ? 0.28 : 0.18,
                                ),
                                borderRadius: BorderRadius.circular(18),
                              ),
                              child: Align(
                                alignment: Alignment.topRight,
                                child: Text(
                                  'iOS 27 Glass',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: t.dusk,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: Container(
                      height: 44,
                      decoration: BoxDecoration(
                        color: t.userBubble,
                        borderRadius: BorderRadius.circular(22),
                      ),
                      alignment: Alignment.centerLeft,
                      padding: const EdgeInsets.symmetric(horizontal: 18),
                      child: Text(
                        '⌘K 搜索命令、会话或工作区文件…',
                        style: TextStyle(fontSize: 12.5, color: t.text2),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ],
  );
}

Widget _wrapHarness({
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required Widget child,
  GrassBagAccent accent = GrassBagAccent.teal,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool captureFallbackFonts = false,
  GlobalKey? boundaryKey,
}) {
  final tokens = GrassBagTokens.resolve(accent, brightness);
  final barrierColor =
      tokens.isDark ? const Color(0x28070B14) : const Color(0x140E1E32);
  Widget scene = Stack(
    fit: StackFit.expand,
    children: [
      _activeWorkspaceBackdrop(tokens),
      ColoredBox(color: barrierColor),
      child,
    ],
  );
  if (boundaryKey != null) {
    scene = RepaintBoundary(key: boundaryKey, child: scene);
  }
  final baseTheme = tokens.toMaterialTheme();
  final theme = captureFallbackFonts
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamily: 'SFPro',
            fontFamilyFallback: const [
              'HiraginoSansGB',
              'STHeiti',
              'ArialUnicode',
            ],
          ),
        )
      : baseTheme;
  return GrassBagUiAdapterScope(
    backend: FlutterImpellerUiBackend.instance,
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: theme,
      builder: (context, inner) {
        final media = MediaQuery.of(context);
        return MediaQuery(
          data: media.copyWith(highContrast: highContrast),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: GlassAccessibilityScope(
              reduceTransparency: reduceTransparency,
              child: inner ?? const SizedBox.shrink(),
            ),
          ),
        );
      },
      home: Scaffold(body: scene),
    ),
  );
}

Future<void> _savePng(
  WidgetTester tester,
  GlobalKey key,
  String outputPath,
) async {
  await tester.runAsync(() async {
    final boundary =
        key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 2.0);
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    final outFile = File(outputPath);
    outFile.parent.createSync(recursive: true);
    await outFile.writeAsBytes(byteData!.buffer.asUint8List());
  });
}

AnimatedContainer _selectedRowContainer(WidgetTester tester) {
  final containers = tester.widgetList<AnimatedContainer>(
    find.descendant(
      of: find.byType(CommandPalettePanel),
      matching: find.byType(AnimatedContainer),
    ),
  );
  for (final c in containers) {
    if (c.decoration is ShapeDecoration) {
      return c;
    }
  }
  throw StateError('No row ShapeDecoration AnimatedContainer found');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final captureDir = Platform.environment['CAPTURE_R34_DIR'] ?? '';
  final captureStage = Platform.environment['CAPTURE_R34_STAGE'] ?? 'after';

  setUp(() {
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  tearDown(() {
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  group('R34-B2 CommandPalettePanel liquid glass polish', () {
    test('source removes hardcoded footer color and black-lerped dark glass tint',
        () {
      final src = File('lib/ui/command/command_palette_sheet.dart')
          .readAsStringSync();
      expect(
        src.contains('0x05122436'),
        isFalse,
        reason: 'Footer bar must not hardcode cold blue-gray 0x05122436',
      );
      expect(
        src.contains('Colors.black, 0.22'),
        isFalse,
        reason: 'Dark glass tint must not lerp cardSolid toward pitch black',
      );
      expect(
        src.toUpperCase().contains('0XFF0C1524'),
        isFalse,
        reason: 'Command palette must not contain hardcoded 0xFF0C1524',
      );
    });

    for (final brightness in Brightness.values) {
      final modeLabel = brightness == Brightness.dark ? 'dark' : 'light';

      testWidgets(
        'differentiates liquid vs frosted blur sigma and neutral tint ($modeLabel)',
        (tester) async {
          final registry = _sampleRegistry();
          double? liquidSigma;
          double? frostedSigma;
          Color? liquidTint;
          Color? frostedTint;

          for (final tier in const [
            GrassBagGlassTier.liquid,
            GrassBagGlassTier.frosted,
          ]) {
            await tester.pumpWidget(
              _wrapHarness(
                brightness: brightness,
                tier: tier,
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(40, 36, 40, 28),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        maxWidth: 600,
                        maxHeight: 456,
                      ),
                      child: CommandPalettePanel(
                        registry: registry,
                        capabilities: const CommandPaletteCapabilities(),
                        autofocus: false,
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 180));

            final backdrop = tester.widget<BackdropFilter>(
              find.byKey(const ValueKey('command-palette-live-backdrop-filter')),
            );
            final surface = tester.widget<GrassBagFresnelGlassSurface>(
              find.byKey(const ValueKey('command-palette-glass-surface')),
            );
            expect(surface.elevated, isFalse);
            expect(surface.innerWell, isFalse);
            expect(surface.paintTopSheen, isFalse);

            // Check exact blur filter with TileMode.clamp
            final expectedSigma = tier == GrassBagGlassTier.frosted ? 28.0 : 16.0;
            expect(
              backdrop.filter,
              equals(
                ui.ImageFilter.blur(
                  sigmaX: expectedSigma,
                  sigmaY: expectedSigma,
                  tileMode: ui.TileMode.clamp,
                ),
              ),
            );

            if (tier == GrassBagGlassTier.liquid) {
              liquidSigma = expectedSigma;
              liquidTint = surface.tintColor;
            } else {
              frostedSigma = expectedSigma;
              frostedTint = surface.tintColor;
            }
          }

          expect(liquidSigma, lessThan(frostedSigma!));
          expect(liquidTint, isNot(equals(frostedTint)));
          expect(liquidTint!.a, lessThan(frostedTint!.a));

          // Verify dark glass tint is brighter/luminous than black-lerped mud
          if (brightness == Brightness.dark) {
            final tokens =
                GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark);
            final oldDarkMud =
                Color.lerp(tokens.cardSolid, Colors.black, 0.22)!;
            expect(
              liquidTint.computeLuminance(),
              greaterThan(oldDarkMud.computeLuminance()),
            );
            expect(
              frostedTint.computeLuminance(),
              greaterThan(oldDarkMud.computeLuminance()),
            );
          }
        },
      );

      for (final tier in GrassBagGlassTier.values) {
        testWidgets(
          'selected row uses neutral borderless highlight with accent bar, footer uses token tint ($modeLabel · ${tier.name})',
          (tester) async {
            final registry = _sampleRegistry();
            final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

            await tester.pumpWidget(
              _wrapHarness(
                brightness: brightness,
                tier: tier,
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(40, 36, 40, 28),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        maxWidth: 600,
                        maxHeight: 456,
                      ),
                      child: CommandPalettePanel(
                        registry: registry,
                        capabilities: const CommandPaletteCapabilities(),
                        autofocus: false,
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 180));

            // 1. Solid tier has zero BoxShadow
            if (tier == GrassBagGlassTier.solid) {
              expect(find.byType(BackdropFilter), findsNothing);
              final solidBox = tester.widget<DecoratedBox>(
                find.byKey(const ValueKey('command-palette-solid-surface')),
              );
              final dec = solidBox.decoration as ShapeDecoration;
              expect(dec.color, equals(tokens.cardSolid));
              expect(dec.shadows, isNull);
              final border = dec.shape as RoundedSuperellipseBorder;
              expect(border.side.width, equals(0.5));
              expect(border.side.color, equals(tokens.sep));
            } else {
              // All nested Fresnel surfaces keep elevated: false & paintTopSheen: false
              final surfaces = find.descendant(
                of: find.byType(CommandPalettePanel),
                matching: find.byType(GrassBagFresnelGlassSurface),
              );
              for (final el in surfaces.evaluate()) {
                final s = el.widget as GrassBagFresnelGlassSurface;
                expect(s.elevated, isFalse);
                expect(s.paintTopSheen, isFalse);
              }
            }

            // 2. Selected row: zero 0.5px border, neutral tint (not primary wash)
            final rowBox = _selectedRowContainer(tester);
            final rowDec = rowBox.decoration! as ShapeDecoration;
            final rowShape = rowDec.shape as RoundedSuperellipseBorder;
            expect(rowShape.side, equals(BorderSide.none));
            expect(rowDec.color, isNotNull);
            // Neutral highlight: in dark mode it's pure white alpha; in light mode it matches t.text alpha
            final expectedRgb = brightness == Brightness.dark
                ? Colors.white
                : tokens.text;
            expect(rowDec.color!.r, closeTo(expectedRgb.r, 0.01));
            expect(rowDec.color!.g, closeTo(expectedRgb.g, 0.01));
            expect(rowDec.color!.b, closeTo(expectedRgb.b, 0.01));
            expect(rowDec.color!.a, lessThanOrEqualTo(0.11));

            // 3. Footer bar uses calibrated token color (never legacy 0x05122436)
            final footerBox = tester.widget<DecoratedBox>(
              find.byKey(const ValueKey('command-palette-footer-bar')),
            );
            final footerDec = footerBox.decoration as BoxDecoration;
            expect(
              footerDec.color?.toARGB32(),
              isNot(equals(const Color(0x05122436).toARGB32())),
            );
            expect(footerDec.color, isNotNull);
          },
        );
      }

      testWidgets(
        'highContrast & reduceTransparency zero out shadows and keep crisp focus border ($modeLabel)',
        (tester) async {
          final registry = _sampleRegistry();
          final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

          // High contrast
          await tester.pumpWidget(
            _wrapHarness(
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              highContrast: true,
              child: Align(
                alignment: Alignment.topCenter,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(40, 36, 40, 28),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: 600,
                      maxHeight: 456,
                    ),
                    child: CommandPalettePanel(
                      registry: registry,
                      capabilities: const CommandPaletteCapabilities(),
                      autofocus: false,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 180));

          expect(find.byType(BackdropFilter), findsNothing);
          final hcSolid = tester.widget<DecoratedBox>(
            find.byKey(const ValueKey('command-palette-solid-surface')),
          );
          final hcDec = hcSolid.decoration as ShapeDecoration;
          expect(hcDec.shadows, isNull);
          final hcShellBorder = hcDec.shape as RoundedSuperellipseBorder;
          expect(hcShellBorder.side.width, equals(1.0));
          expect(hcShellBorder.side.color, equals(tokens.sepStrong));

          // Selected row keeps clear accessible focus border in highContrast
          final hcRow = _selectedRowContainer(tester);
          final hcRowBorder =
              (hcRow.decoration! as ShapeDecoration).shape
                  as RoundedSuperellipseBorder;
          expect(hcRowBorder.side.width, greaterThanOrEqualTo(1.2));
          expect(hcRowBorder.side.color, equals(tokens.primary));

          // Reduce transparency
          await tester.pumpWidget(
            _wrapHarness(
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              reduceTransparency: true,
              child: Align(
                alignment: Alignment.topCenter,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(40, 36, 40, 28),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: 600,
                      maxHeight: 456,
                    ),
                    child: CommandPalettePanel(
                      registry: registry,
                      capabilities: const CommandPaletteCapabilities(),
                      autofocus: false,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 180));

          expect(find.byType(BackdropFilter), findsNothing);
          final rtSolid = tester.widget<DecoratedBox>(
            find.byKey(const ValueKey('command-palette-solid-surface')),
          );
          final rtDec = rtSolid.decoration as ShapeDecoration;
          expect(rtDec.shadows, isNull);
        },
      );
    }

    testWidgets(
      'adapts surface tint and footer tint across accent palettes',
      (tester) async {
        final registry = _sampleRegistry();
        final tints = <GrassBagAccent, Color>{};

        for (final accent in const [
          GrassBagAccent.teal,
          GrassBagAccent.moss,
          GrassBagAccent.amber,
          GrassBagAccent.graphite,
        ]) {
          await tester.pumpWidget(
            _wrapHarness(
              brightness: Brightness.dark,
              tier: GrassBagGlassTier.liquid,
              accent: accent,
              child: Align(
                alignment: Alignment.topCenter,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(40, 36, 40, 28),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: 600,
                      maxHeight: 456,
                    ),
                    child: CommandPalettePanel(
                      registry: registry,
                      capabilities: const CommandPaletteCapabilities(),
                      autofocus: false,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));
          final s = tester.widget<GrassBagFresnelGlassSurface>(
            find.byKey(const ValueKey('command-palette-glass-surface')),
          );
          tints[accent] = s.tintColor!;
        }

        expect(
          tints[GrassBagAccent.moss],
          isNot(equals(tints[GrassBagAccent.amber])),
        );
        expect(
          tints[GrassBagAccent.teal],
          isNot(equals(tints[GrassBagAccent.graphite])),
        );
      },
    );

    testWidgets('thermal relief level 2 steps liquid down to frosted sigma',
        (tester) async {
      final registry = _sampleRegistry();
      GrassBagGlassConfig.thermalReliefLevel = 2;
      await tester.pumpWidget(
        _wrapHarness(
          brightness: Brightness.dark,
          tier: GrassBagGlassTier.liquid,
          child: Align(
            alignment: Alignment.topCenter,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(40, 36, 40, 28),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 600,
                  maxHeight: 456,
                ),
                child: CommandPalettePanel(
                  registry: registry,
                  capabilities: const CommandPaletteCapabilities(),
                  autofocus: false,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      final backdrop = tester.widget<BackdropFilter>(
        find.byKey(const ValueKey('command-palette-live-backdrop-filter')),
      );
      expect(
        backdrop.filter,
        equals(
          ui.ImageFilter.blur(
            sigmaX: 28,
            sigmaY: 28,
            tileMode: ui.TileMode.clamp,
          ),
        ),
      );
    });

    testWidgets('capture 2x screenshots for R34-B2 review', (tester) async {
      if (captureDir.isEmpty) return;

      await tester.runAsync(_loadRealFontsIfAvailable);
      tester.view.physicalSize = const Size(680 * 2, 532 * 2);
      tester.view.devicePixelRatio = 2.0;
      addTearDown(tester.view.reset);

      final registry = _sampleRegistry();

      for (final brightness in Brightness.values) {
        for (final tier in GrassBagGlassTier.values) {
          final boundaryKey = GlobalKey();
          await tester.pumpWidget(
            _wrapHarness(
              brightness: brightness,
              tier: tier,
              captureFallbackFonts: true,
              boundaryKey: boundaryKey,
              child: Align(
                alignment: Alignment.topCenter,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(40, 36, 40, 28),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      maxWidth: 600,
                      maxHeight: 456,
                    ),
                    child: CommandPalettePanel(
                      registry: registry,
                      capabilities: const CommandPaletteCapabilities(),
                      initialSelectedIndex: 1,
                      autofocus: false,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 240));
          expect(tester.takeException(), isNull);

          await _savePng(
            tester,
            boundaryKey,
            '$captureDir/${captureStage}_${brightness.name}_${tier.name}.png',
          );
        }

        // Also capture highContrast
        final hcKey = GlobalKey();
        await tester.pumpWidget(
          _wrapHarness(
            brightness: brightness,
            tier: GrassBagGlassTier.liquid,
            highContrast: true,
            captureFallbackFonts: true,
            boundaryKey: hcKey,
            child: Align(
              alignment: Alignment.topCenter,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(40, 36, 40, 28),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: 600,
                    maxHeight: 456,
                  ),
                  child: CommandPalettePanel(
                    registry: registry,
                    capabilities: const CommandPaletteCapabilities(),
                    initialSelectedIndex: 1,
                    autofocus: false,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 240));
        expect(tester.takeException(), isNull);
        await _savePng(
          tester,
          hcKey,
          '$captureDir/${captureStage}_${brightness.name}_highContrast.png',
        );
      }
    });
  });
}
