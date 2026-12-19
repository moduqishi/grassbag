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
import 'package:grassbag/theme/grassbag_ios27_primitives.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/common/grassbag_page_transitions.dart';
import 'package:grassbag/ui/settings/local_runtime_progress.dart';
import 'package:grassbag/ui/settings/settings_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

const _kFallbackFamilies = <String>[
  'SFPro',
  'Hiragino Sans GB',
  'HiraginoSansGB',
  'ArialUnicode',
];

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
  await tryLoad(
    'ArialUnicode',
    ['/System/Library/Fonts/Supplemental/Arial Unicode.ttf'],
  );
  await tryLoad('FlutterTest', cjk);
  await tryLoad('Roboto', cjk);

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

/// Multi-color active backdrop so translucent Liquid Glass refraction,
/// rim catchlights, and online-dot cutout translucency are unmistakably visible.
class _RichActiveBackdrop extends StatelessWidget {
  const _RichActiveBackdrop({required this.isDark, required this.child});

  final bool isDark;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final base = isDark ? const Color(0xFF0B0D12) : const Color(0xFFEBF1F8);
    return Stack(
      fit: StackFit.expand,
      children: [
        ColoredBox(color: base),
        Positioned(
          left: -90,
          top: -70,
          width: 340,
          height: 340,
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: isDark
                    ? const [Color(0xFF1A6EFF), Color(0x001A6EFF)]
                    : const [Color(0xFF4CA8FF), Color(0x004CA8FF)],
              ),
            ),
          ),
        ),
        Positioned(
          right: -70,
          top: 40,
          width: 320,
          height: 320,
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: isDark
                    ? const [Color(0xFFFF5A8A), Color(0x00FF5A8A)]
                    : const [Color(0xFFFF7AA2), Color(0x00FF7AA2)],
              ),
            ),
          ),
        ),
        Positioned(
          left: 110,
          bottom: -110,
          width: 360,
          height: 360,
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: isDark
                    ? const [Color(0xFF20C997), Color(0x0020C997)]
                    : const [Color(0xFF38D9A9), Color(0x0038D9A9)],
              ),
            ),
          ),
        ),
        Positioned(
          right: 60,
          bottom: -70,
          width: 300,
          height: 300,
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: RadialGradient(
                colors: isDark
                    ? const [Color(0xFFFFA94D), Color(0x00FFA94D)]
                    : const [Color(0xFFFFC078), Color(0x00FFC078)],
              ),
            ),
          ),
        ),
        CustomPaint(painter: _BackdropRibbonsPainter(isDark: isDark)),
        child,
      ],
    );
  }
}

class _BackdropRibbonsPainter extends CustomPainter {
  const _BackdropRibbonsPainter({required this.isDark});

  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final p1 = Paint()
      ..color = (isDark ? const Color(0xFF7B61FF) : const Color(0xFF748FFC))
          .withValues(alpha: isDark ? 0.30 : 0.28)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 24);
    final path1 = Path()
      ..moveTo(0, size.height * 0.65)
      ..cubicTo(
        size.width * 0.25,
        size.height * 0.25,
        size.width * 0.65,
        size.height * 0.85,
        size.width,
        size.height * 0.30,
      )
      ..lineTo(size.width, size.height * 0.56)
      ..cubicTo(
        size.width * 0.65,
        size.height * 1.02,
        size.width * 0.28,
        size.height * 0.48,
        0,
        size.height * 0.84,
      )
      ..close();
    canvas.drawPath(path1, p1);
  }

  @override
  bool shouldRepaint(covariant _BackdropRibbonsPainter old) =>
      old.isDark != isDark;
}

ProviderContainer _makeContainer({
  required GrassBagGlassTier tier,
  required Brightness brightness,
  GrassBagAccent accent = GrassBagAccent.teal,
}) {
  final container = ProviderContainer();
  const host = ManagedHost(
    id: 'host-studio-mac',
    isLocal: false,
    name: '工作室 MacBook Pro',
    address: 'http://192.168.10.24:3081',
    latency: '8ms',
    online: true,
    bridged: true,
  );
  container.read(appProvider.notifier).state = container.read(appProvider).copyWith(
    glassTier: tier,
    accent: accent,
    isDark: brightness == Brightness.dark,
    hosts: const [host],
    activeHostId: host.id,
    connectionPhase: ConnectionPhase.connected,
    initialDomainsHydrated: true,
    accountSnapshot: const {
      'state': {
        'links': {'account': 'https://example.com/account'},
        'profile': {'name': 'GrassBag Studio', 'email': 'studio@example.com'},
        'balance': {'available': '128.40', 'currency': 'CNY'},
      },
    },
  );
  return container;
}

ThemeData _buildTheme(Brightness brightness, GrassBagAccent accent) {
  final tokens = GrassBagTokens.resolve(accent, brightness);
  final base = tokens.toMaterialTheme();
  return base.copyWith(
    scaffoldBackgroundColor: Colors.transparent,
    textTheme: base.textTheme.apply(
      fontFamily: 'Roboto',
      fontFamilyFallback: _kFallbackFamilies,
    ),
  );
}

Future<void> _pumpSettings(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  required Size logicalSize,
  required SettingsSection? initialSection,
  GlobalKey? boundaryKey,
  bool highContrast = false,
  bool disableAnimations = false,
  bool useRichBackdrop = false,
}) async {
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = Size(
    logicalSize.width * 2.0,
    logicalSize.height * 2.0,
  );
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  final container = _makeContainer(tier: tier, brightness: brightness);
  addTearDown(container.dispose);

  Widget body = SettingsPage(
    key: ValueKey('r30-$brightness-$initialSection-$tier-$highContrast'),
    initialSection: initialSection,
    onOpenWebUi: () {},
  );
  if (useRichBackdrop) {
    body = _RichActiveBackdrop(
      isDark: brightness == Brightness.dark,
      child: body,
    );
  }
  if (boundaryKey != null) {
    body = RepaintBoundary(key: boundaryKey, child: body);
  }

  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _buildTheme(brightness, GrassBagAccent.teal),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            highContrast: highContrast,
            disableAnimations: disableAnimations,
          ),
          child: child!,
        ),
        home: DefaultTextStyle.merge(
          style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
          child: GrassBagGlassTierScope(
            tier: tier,
            child: Scaffold(
              backgroundColor: Colors.transparent,
              body: body,
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 280));
}

Future<void> _pumpStepper(
  WidgetTester tester, {
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
  bool disableAnimations = false,
  int activeIndex = 1,
}) async {
  tester.view.devicePixelRatio = 2.0;
  tester.view.physicalSize = const Size(420 * 2.0, 140 * 2.0);
  addTearDown(() {
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });

  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: _buildTheme(brightness, GrassBagAccent.teal),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
          highContrast: highContrast,
          disableAnimations: disableAnimations,
        ),
        child: child!,
      ),
      home: GrassBagGlassTierScope(
        tier: tier,
        child: Scaffold(
          body: Center(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: GrassBagThreeStageStepper(
                steps: kLocalContainerInitSteps,
                activeIndex: activeIndex,
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump(const Duration(milliseconds: 260));
}

Future<void> _savePng(
  WidgetTester tester,
  GlobalKey key,
  String path,
) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final img = await boundary.toImage(pixelRatio: 2.0);
    final bytes = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    final f = File(path);
    f.parent.createSync(recursive: true);
    f.writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final shotDir = Platform.environment['GB_R30_B2_SHOT_DIR']?.trim() ?? '';
  final stage = Platform.environment['GB_R30_B2_STAGE']?.trim() ?? 'after';
  final verifyPolished = stage != 'before';

  setUp(() {
    GrassBagController.disableAutoAppUpdateCheck = true;
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  tearDown(() {
    GrassBagController.disableAutoAppUpdateCheck = false;
  });

  if (verifyPolished) {
    for (final brightness in Brightness.values) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';

      testWidgets(
        'Phone Hero avatar ring & online dot differentiate liquid/frosted/solid/hc ($mode)',
        (tester) async {
          for (final tier in GrassBagGlassTier.values) {
            await _pumpSettings(
              tester,
              brightness: brightness,
              tier: tier,
              logicalSize: const Size(390, 844),
              initialSection: null,
            );
            expect(tester.takeException(), isNull);

            final ringRim = tester.widget<CustomPaint>(
              find.byKey(const ValueKey('settings-hero-avatar-ring-rim')),
            );
            final ringBox = tester.widget<Container>(
              find.byKey(const ValueKey('settings-hero-avatar-ring')),
            );
            final ringDec = ringBox.decoration! as BoxDecoration;

            final dotBox = tester.widget<Container>(
              find.byKey(const ValueKey('settings-hero-online-dot')),
            );
            final dotDec = dotBox.decoration! as BoxDecoration;
            final dotBorder = dotDec.border! as Border;

            if (tier == GrassBagGlassTier.solid) {
              expect(ringRim.foregroundPainter, isNull);
              expect(ringDec.border, isA<Border>());
              expect((ringDec.border! as Border).top.width, greaterThanOrEqualTo(0.8));
              expect(dotBorder.top.color.a, closeTo(1.0, 0.01));
              expect(dotBorder.top.width, greaterThanOrEqualTo(1.7));
            } else {
              expect(ringRim.foregroundPainter, isA<GrassBagFresnelRimPainter>());
              final rim = ringRim.foregroundPainter! as GrassBagFresnelRimPainter;
              expect(rim.isCircle, isTrue);
              expect(rim.frosted, equals(tier == GrassBagGlassTier.frosted));
              expect(ringDec.border, isNull);
              // Glass-adaptive cutout: translucent, never harsh opaque cardSolid ring.
              expect(dotBorder.top.color.a, lessThan(0.75));
              expect(dotBorder.top.width, lessThan(1.6));
              final dotRim = tester.widget<CustomPaint>(
                find.byKey(const ValueKey('settings-hero-online-dot-rim')),
              );
              expect(dotRim.foregroundPainter, isA<GrassBagFresnelRimPainter>());
              expect((dotRim.foregroundPainter! as GrassBagFresnelRimPainter).isCircle, isTrue);
            }
          }

          // High contrast forces solid border on non-solid tier
          await _pumpSettings(
            tester,
            brightness: brightness,
            tier: GrassBagGlassTier.liquid,
            logicalSize: const Size(390, 844),
            initialSection: null,
            highContrast: true,
          );
          expect(tester.takeException(), isNull);
          final hcRim = tester.widget<CustomPaint>(
            find.byKey(const ValueKey('settings-hero-avatar-ring-rim')),
          );
          final hcRingDec = tester
              .widget<Container>(find.byKey(const ValueKey('settings-hero-avatar-ring')))
              .decoration! as BoxDecoration;
          final hcDotBorder = (tester
                  .widget<Container>(find.byKey(const ValueKey('settings-hero-online-dot')))
                  .decoration! as BoxDecoration)
              .border! as Border;
          expect(hcRim.foregroundPainter, isNull);
          expect(hcRingDec.border, isA<Border>());
          expect((hcRingDec.border! as Border).top.width, greaterThanOrEqualTo(1.1));
          expect(hcDotBorder.top.color.a, closeTo(1.0, 0.01));
        },
      );

      testWidgets(
        'iPad Split sidebar account card removes manual LinearGradient and differentiates tiers ($mode)',
        (tester) async {
          for (final selectedSection in [SettingsSection.account, SettingsSection.appearance]) {
            final isSelected = selectedSection == SettingsSection.account;
            for (final tier in GrassBagGlassTier.values) {
              await _pumpSettings(
                tester,
                brightness: brightness,
                tier: tier,
                logicalSize: const Size(1180, 820),
                initialSection: selectedSection,
              );
              expect(tester.takeException(), isNull);

              final accountRow = find.byKey(const ValueKey('settings-hero-account-row'));
              final accountCard = tester.widget<AnimatedContainer>(
                find.descendant(of: accountRow, matching: find.byType(AnimatedContainer)).first,
              );
              final cardDec = accountCard.decoration! as ShapeDecoration;
              expect(cardDec.gradient, isNull,
                  reason: 'iPad sidebar account card must not use manual LinearGradient');
              expect(cardDec.shadows, isNull);
              expect(
                (cardDec.shape as RoundedSuperellipseBorder).borderRadius,
                BorderRadius.circular(GrassBagPageTransitionsBuilder.kPadSidebarInnerRadius),
              );

              final avatarBox = tester.widget<Container>(
                find.descendant(
                  of: find.byKey(const ValueKey('settings-hero-avatar-badge')),
                  matching: find.byType(Container),
                ).first,
              );
              final avatarDec = avatarBox.decoration! as BoxDecoration;
              expect(avatarDec.gradient, isNull,
                  reason: 'iPad sidebar account avatar must not use manual LinearGradient');

              final cardRim = tester.widget<CustomPaint>(
                find.byKey(const ValueKey('settings-split-account-rim')),
              );
              final dotBorder = (tester
                      .widget<Container>(find.byKey(const ValueKey('settings-hero-online-dot')))
                      .decoration! as BoxDecoration)
                  .border! as Border;

              if (tier == GrassBagGlassTier.solid) {
                expect(cardRim.foregroundPainter, isNull);
                if (isSelected) {
                  expect(
                    (cardDec.shape as RoundedSuperellipseBorder).side.style,
                    BorderStyle.solid,
                  );
                }
                expect(dotBorder.top.color.a, closeTo(1.0, 0.01));
              } else {
                expect(cardRim.foregroundPainter, isA<GrassBagFresnelRimPainter>());
                expect(
                  (cardDec.shape as RoundedSuperellipseBorder).side,
                  BorderSide.none,
                );
                expect(dotBorder.top.color.a, lessThan(0.75));
              }

              // Unselected sidebar account card keeps neutral borderless shell across all tiers.
              if (!isSelected) {
                expect(
                  (cardDec.shape as RoundedSuperellipseBorder).side,
                  BorderSide.none,
                );
              }
            }
          }
        },
      );

      testWidgets(
        'Theme swatch dots use FresnelRim(isCircle: true) in liquid/frosted and solid border in solid/hc ($mode)',
        (tester) async {
          for (final tier in GrassBagGlassTier.values) {
            await _pumpSettings(
              tester,
              brightness: brightness,
              tier: tier,
              logicalSize: const Size(1180, 820),
              initialSection: SettingsSection.appearance,
            );
            expect(tester.takeException(), isNull);

            final swatchLabel = find.text('主题色');
            if (swatchLabel.evaluate().isNotEmpty) {
              await tester.ensureVisible(swatchLabel);
              await tester.pump(const Duration(milliseconds: 200));
            }

            for (final acc in GrassBagAccent.values) {
              final rim = tester.widget<CustomPaint>(
                find.byKey(ValueKey('settings-theme-swatch-rim-${acc.name}')),
              );
              final dot = tester.widget<AnimatedContainer>(
                find.byKey(ValueKey('settings-theme-swatch-dot-${acc.name}')),
              );
              final dec = dot.decoration! as BoxDecoration;
              if (tier == GrassBagGlassTier.solid) {
                expect(rim.foregroundPainter, isNull);
                expect(dec.border, isA<Border>());
              } else {
                expect(rim.foregroundPainter, isA<GrassBagFresnelRimPainter>());
                final fp = rim.foregroundPainter! as GrassBagFresnelRimPainter;
                expect(fp.isCircle, isTrue);
                expect(fp.frosted, equals(tier == GrassBagGlassTier.frosted));
                expect(dec.border, isNull);
              }
            }
          }
        },
      );

      testWidgets(
        'GrassBagThreeStageStepper nodes use FresnelRim(isCircle: true) in liquid/frosted and solid border in solid/hc ($mode)',
        (tester) async {
          for (final tier in GrassBagGlassTier.values) {
            await _pumpStepper(tester, brightness: brightness, tier: tier);
            expect(tester.takeException(), isNull);

            for (var i = 0; i < 3; i++) {
              final nodeRim = tester.widget<CustomPaint>(
                find.byKey(ValueKey('stepper-node-rim-$i')),
              );
              final nodeDec = tester
                  .widget<AnimatedContainer>(find.byKey(ValueKey('stepper-node-$i')))
                  .decoration! as BoxDecoration;

              if (tier == GrassBagGlassTier.solid) {
                expect(nodeRim.foregroundPainter, isNull);
                expect(nodeDec.border, isA<Border>());
              } else {
                expect(nodeRim.foregroundPainter, isA<GrassBagFresnelRimPainter>());
                final fp = nodeRim.foregroundPainter! as GrassBagFresnelRimPainter;
                expect(fp.isCircle, isTrue);
                expect(fp.frosted, equals(tier == GrassBagGlassTier.frosted));
                expect(nodeDec.border, isNull);
              }
            }

            final connRim = tester.widget<CustomPaint>(
              find.byKey(const ValueKey('stepper-connector-rim-0')),
            );
            if (tier == GrassBagGlassTier.solid) {
              expect(connRim.foregroundPainter, isNull);
            } else {
              expect(connRim.foregroundPainter, isA<GrassBagFresnelRimPainter>());
              expect((connRim.foregroundPainter! as GrassBagFresnelRimPainter).isPill, isTrue);
            }
          }

          // High contrast restores solid borders on nodes and drops connector inner-well rim.
          await _pumpStepper(
            tester,
            brightness: brightness,
            tier: GrassBagGlassTier.liquid,
            highContrast: true,
          );
          expect(tester.takeException(), isNull);
          for (var i = 0; i < 3; i++) {
            final nodeRim = tester.widget<CustomPaint>(
              find.byKey(ValueKey('stepper-node-rim-$i')),
            );
            final nodeDec = tester
                .widget<AnimatedContainer>(find.byKey(ValueKey('stepper-node-$i')))
                .decoration! as BoxDecoration;
            expect(nodeRim.foregroundPainter, isNull);
            expect(nodeDec.border, isA<Border>());
            expect((nodeDec.border! as Border).top.width, greaterThanOrEqualTo(1.0));
          }
          expect(
            tester
                .widget<CustomPaint>(find.byKey(const ValueKey('stepper-connector-rim-0')))
                .foregroundPainter,
            isNull,
          );
        },
      );
    }
  }

  testWidgets('capture R30-B2 comparison sheets when GB_R30_B2_SHOT_DIR is set', (tester) async {
    if (shotDir.isEmpty) return;
    await tester.runAsync(_loadRealFontsIfAvailable);

    // Capture a rich, multi-color active sheet per brightness containing:
    // 1. iPad Split Account Card (selected + unselected) across liquid/frosted/solid
    // 2. Phone Hero Account Card (avatar outer ring + online dot)
    // 3. Theme Swatch Palette (6 accents)
    // 4. GrassBagThreeStageStepper (activeIndex = 1)
    for (final brightness in Brightness.values) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      final isDark = brightness == Brightness.dark;

      // Sheet A: Real SettingsPage iPad Split (selected account) - liquid & frosted & solid
      for (final tier in GrassBagGlassTier.values) {
        final splitAcctKey = GlobalKey();
        await _pumpSettings(
          tester,
          brightness: brightness,
          tier: tier,
          logicalSize: const Size(1180, 820),
          initialSection: SettingsSection.account,
          boundaryKey: splitAcctKey,
          useRichBackdrop: true,
        );
        await _savePng(
          tester,
          splitAcctKey,
          '$shotDir/${stage}_split_account_${mode}_${tier.name}.png',
        );
      }

      // Sheet B: Real SettingsPage iPad Split (appearance + swatches) - liquid & frosted & solid
      for (final tier in GrassBagGlassTier.values) {
        final key = GlobalKey();
        await _pumpSettings(
          tester,
          brightness: brightness,
          tier: tier,
          logicalSize: const Size(1180, 820),
          initialSection: SettingsSection.appearance,
          boundaryKey: key,
          useRichBackdrop: true,
        );
        final swatchLabel = find.text('主题色');
        if (swatchLabel.evaluate().isNotEmpty) {
          await tester.ensureVisible(swatchLabel);
          await tester.pump(const Duration(milliseconds: 220));
        }
        await _savePng(
          tester,
          key,
          '$shotDir/${stage}_split_swatches_${mode}_${tier.name}.png',
        );
      }

      // Sheet C: Real SettingsPage Phone Hero - liquid & frosted & solid
      for (final tier in GrassBagGlassTier.values) {
        final key = GlobalKey();
        await _pumpSettings(
          tester,
          brightness: brightness,
          tier: tier,
          logicalSize: const Size(390, 540),
          initialSection: null,
          boundaryKey: key,
          useRichBackdrop: true,
        );
        await _savePng(
          tester,
          key,
          '$shotDir/${stage}_phone_hero_${mode}_${tier.name}.png',
        );
      }

      // Sheet D: GrassBagThreeStageStepper 3-tier stack on rich active backdrop
      final stepperKey = GlobalKey();
      tester.view.devicePixelRatio = 2.0;
      tester.view.physicalSize = const Size(520 * 2.0, 420 * 2.0);
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _buildTheme(brightness, GrassBagAccent.teal),
          home: DefaultTextStyle.merge(
            style: const TextStyle(fontFamilyFallback: _kFallbackFamilies),
            child: Scaffold(
              body: RepaintBoundary(
                key: stepperKey,
                child: _RichActiveBackdrop(
                  isDark: isDark,
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        for (final tier in GrassBagGlassTier.values) ...[
                          GrassBagGlassTierScope(
                            tier: tier,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 8),
                              child: GrassBagNeutralGlassCard(
                                borderRadius: 20,
                                padding: const EdgeInsets.fromLTRB(18, 12, 18, 16),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '${stage.toUpperCase()} · ${tier.name.toUpperCase()} ($mode)',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        letterSpacing: 0.6,
                                        color: GrassBagTokens.resolve(
                                          GrassBagAccent.teal,
                                          brightness,
                                        ).text2,
                                      ),
                                    ),
                                    const SizedBox(height: 10),
                                    const GrassBagThreeStageStepper(
                                      steps: kLocalContainerInitSteps,
                                      activeIndex: 1,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 260));
      await _savePng(tester, stepperKey, '$shotDir/${stage}_stepper_$mode.png');
    }
  });
}
