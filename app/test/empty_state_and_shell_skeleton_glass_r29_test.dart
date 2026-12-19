import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/chat_empty_state.dart';
import 'package:grassbag/ui/common/feature_state_widgets.dart';
import 'package:grassbag/ui/shell/grassbag_shell.dart';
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

  final materialCandidates = <String>[
    if (Platform.environment['FLUTTER_ROOT'] != null)
      '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
    '/Users/cake/flutter/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  ];
  for (final p in materialCandidates) {
    if (File(p).existsSync()) {
      await tryLoad('MaterialIcons', [p]);
      break;
    }
  }
}

/// Active multi-color atmospheric backdrop so Liquid / Frosted / Solid translucency
/// and absence of dirty theme tinting are unmistakable in comparison renders.
class _VibrantContentBackdrop extends StatelessWidget {
  const _VibrantContentBackdrop({
    required this.isDark,
    required this.child,
  });

  final bool isDark;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: isDark
                  ? const [
                      Color(0xFF0A1424),
                      Color(0xFF152038),
                      Color(0xFF1B1633),
                      Color(0xFF0D202B),
                    ]
                  : const [
                      Color(0xFFEAF3FF),
                      Color(0xFFF9ECFF),
                      Color(0xFFE8FFF4),
                      Color(0xFFFFF1E4),
                    ],
            ),
          ),
        ),
        Positioned(
          left: -40,
          top: 20,
          child: _GlowBlob(
            size: 200,
            color: isDark ? const Color(0xFF1BA9A0) : const Color(0xFF56D4C8),
            alpha: isDark ? 0.36 : 0.42,
          ),
        ),
        Positioned(
          right: -30,
          top: 90,
          child: _GlowBlob(
            size: 220,
            color: isDark ? const Color(0xFF7B61FF) : const Color(0xFF9C8CFF),
            alpha: isDark ? 0.34 : 0.36,
          ),
        ),
        Positioned(
          left: 60,
          bottom: -30,
          child: _GlowBlob(
            size: 210,
            color: isDark ? const Color(0xFFFF7A59) : const Color(0xFFFFA57B),
            alpha: isDark ? 0.28 : 0.36,
          ),
        ),
        Positioned(
          right: 40,
          bottom: 40,
          child: _GlowBlob(
            size: 160,
            color: isDark ? const Color(0xFF34A8FF) : const Color(0xFF66BFFF),
            alpha: isDark ? 0.30 : 0.34,
          ),
        ),
        // Subtle editorial content bands underneath the glass surfaces
        IgnorePointer(
          child: CustomPaint(
            painter: _ContentStreakPainter(isDark: isDark),
          ),
        ),
        child,
      ],
    );
  }
}

class _GlowBlob extends StatelessWidget {
  const _GlowBlob({
    required this.size,
    required this.color,
    required this.alpha,
  });

  final double size;
  final Color color;
  final double alpha;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: RadialGradient(
          colors: [
            color.withValues(alpha: alpha),
            color.withValues(alpha: alpha * 0.25),
            color.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.55, 1.0],
        ),
      ),
    );
  }
}

class _ContentStreakPainter extends CustomPainter {
  const _ContentStreakPainter({required this.isDark});
  final bool isDark;

  @override
  void paint(Canvas canvas, Size size) {
    final stripePaint = Paint()
      ..style = PaintingStyle.fill
      ..color = isDark
          ? Colors.white.withValues(alpha: 0.045)
          : const Color(0xFF0E223A).withValues(alpha: 0.045);
    for (double y = 36; y < size.height; y += 44) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(24, y, size.width - 48, 8),
          const Radius.circular(4),
        ),
        stripePaint,
      );
    }
    final accentPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = (isDark ? const Color(0xFF56D4C8) : const Color(0xFF0D9488))
          .withValues(alpha: isDark ? 0.14 : 0.12);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(size.width * 0.18, size.height * 0.34, size.width * 0.64, 18),
        const Radius.circular(9),
      ),
      accentPaint,
    );
    final warmPaint = Paint()
      ..style = PaintingStyle.fill
      ..color = (isDark ? const Color(0xFFFF8F6B) : const Color(0xFFF97316))
          .withValues(alpha: isDark ? 0.12 : 0.11);
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(size.width * 0.12, size.height * 0.62, size.width * 0.72, 16),
        const Radius.circular(8),
      ),
      warmPaint,
    );
  }

  @override
  bool shouldRepaint(covariant _ContentStreakPainter oldDelegate) =>
      oldDelegate.isDark != isDark;
}

Widget _wrapGlassApp({
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
  bool disableAnimations = false,
  bool realFonts = false,
  ProviderContainer? container,
  required Widget child,
}) {
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final baseTheme = tokens.toMaterialTheme();
  final theme = realFonts
      ? baseTheme.copyWith(
          textTheme: baseTheme.textTheme.apply(
            fontFamily: 'HiraginoSansGB',
            fontFamilyFallback: const ['SFPro', 'ArialUnicode'],
          ),
        )
      : baseTheme;
  final app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    home: Builder(
      builder: (context) {
        final mq = MediaQuery.of(context);
        Widget body = GrassBagGlassTierScope(
          tier: tier,
          child: GlassTheme(
            data: GlassThemeData(
              light: GlassThemeVariant(
                quality: tier == GrassBagGlassTier.solid
                    ? GlassQuality.minimal
                    : GlassQuality.standard,
              ),
              dark: GlassThemeVariant(
                quality: tier == GrassBagGlassTier.solid
                    ? GlassQuality.minimal
                    : GlassQuality.standard,
              ),
            ),
            child: MediaQuery(
              data: mq.copyWith(
                highContrast: highContrast,
                disableAnimations: disableAnimations,
              ),
              child: child,
            ),
          ),
        );
        if (realFonts) {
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
    ),
  );
  if (container != null) {
    return UncontrolledProviderScope(container: container, child: app);
  }
  return ProviderScope(child: app);
}

GrassBagAppState _seedColdLoadingState(
  GrassBagAppState base, {
  required GrassBagGlassTier tier,
}) {
  final now = DateTime(2026, 12, 20, 0, 15).millisecondsSinceEpoch;
  const host = ManagedHost(
    id: 'host-mac-studio',
    isLocal: false,
    name: 'Mac Studio',
    address: 'https://mac-studio.local:8767',
    latency: '14ms',
    online: true,
    bridged: true,
    token: 'test-token',
  );
  const wsMain = WorkspaceItem(
    id: 'ws-main',
    name: 'grassbag',
    path: '/Users/cake/projects/grassbag',
    branch: 'main',
    explicit: true,
    sessionCount: 1,
  );
  const modelEntry = ModelCatalogEntry(
    id: 'claude-sonnet-4',
    name: 'Claude Sonnet 4',
    providerId: 'anthropic',
    providerName: 'Anthropic',
    efforts: [ModelEffortOption(id: 'high', name: 'High')],
    defaultEffort: 'high',
    contextWindow: 200000,
  );
  const modelGroup = ModelCatalogGroup(
    id: 'anthropic',
    name: 'Anthropic',
    routable: true,
    models: [modelEntry],
  );
  final session = ChatSessionItem(
    id: 'sess-loading-1',
    title: '液态玻璃加载态',
    group: '今天',
    workspaceId: wsMain.id,
    workspaceName: wsMain.name,
    cwd: wsMain.path,
    updatedAt: now - 60 * 1000,
  );
  return base.copyWith(
    glassTier: tier,
    activeHostId: host.id,
    hosts: [base.localHost, host],
    connectionPhase: ConnectionPhase.connected,
    hydratingDomains: false,
    loadingSessions: false,
    loadingSession: true,
    workspaces: const [wsMain],
    activeWorkspace: wsMain.id,
    modelGroups: const [modelGroup],
    activeModelId: modelEntry.id,
    activeModelProvider: modelGroup.id,
    modelShort: 'Claude Sonnet 4',
    modelEffortId: 'high',
    modelEffort: '深度',
    sessions: [session],
    activeSessionId: session.id,
    turns: const [],
  );
}

GrassBagAppState _seedEmptyChatState(
  GrassBagAppState base, {
  required GrassBagGlassTier tier,
}) {
  const wsMain = WorkspaceItem(
    id: 'ws-main',
    name: 'grassbag',
    path: '/Users/cake/projects/grassbag',
    branch: 'main',
    explicit: true,
    sessionCount: 0,
  );
  const modelEntry = ModelCatalogEntry(
    id: 'claude-sonnet-4',
    name: 'Claude Sonnet 4',
    providerId: 'anthropic',
    providerName: 'Anthropic',
    efforts: [ModelEffortOption(id: 'high', name: 'High')],
    defaultEffort: 'high',
    contextWindow: 200000,
  );
  const modelGroup = ModelCatalogGroup(
    id: 'anthropic',
    name: 'Anthropic',
    routable: true,
    models: [modelEntry],
  );
  return base.copyWith(
    glassTier: tier,
    connectionPhase: ConnectionPhase.connected,
    hydratingDomains: false,
    workspaces: const [wsMain],
    activeWorkspace: wsMain.id,
    modelGroups: const [modelGroup],
    activeModelId: modelEntry.id,
    activeModelProvider: modelGroup.id,
    modelShort: 'Claude Sonnet 4',
    modelEffortId: 'high',
    modelEffort: '深度',
  );
}

Future<void> _savePng(WidgetTester tester, GlobalKey key, String path) async {
  await tester.runAsync(() async {
    final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 2.0);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    final file = File(path);
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(data!.buffer.asUint8List());
    image.dispose();
  });
}

List<CustomPaint> _fresnelRimPaints(WidgetTester tester, Finder scope) {
  return tester
      .widgetList<CustomPaint>(
        find.descendant(of: scope, matching: find.byType(CustomPaint)),
      )
      .where((cp) => cp.foregroundPainter is GrassBagFresnelRimPainter)
      .toList();
}

DecoratedBox _surfaceDecoratedBox(WidgetTester tester, Finder surfaceFinder) {
  return tester.widget<DecoratedBox>(
    find.descendant(of: surfaceFinder, matching: find.byType(DecoratedBox)).first,
  );
}

GrassBagFeatureEmptyCard _sampleFeatureEmptyCard(GrassBagGlassTier tier) {
  return GrassBagFeatureEmptyCard(
    icon: CupertinoIcons.sparkles,
    title: '暂无运行中的后台任务',
    subtitle: '清透中性白玻璃，三档材质清晰过渡',
    actionLabel: '新建任务',
    actionIcon: CupertinoIcons.plus,
    onAction: () {},
    secondaryActionLabel: '刷新列表',
    secondaryActionIcon: CupertinoIcons.refresh,
    onSecondaryAction: () {},
    primaryAction: false,
    tier: tier,
  );
}

void main() {
  final shotDir = Platform.environment['GB_R29_SHOT_DIR'] ?? '';
  final shotPrefix = Platform.environment['GB_R29_SHOT_PREFIX'] ?? 'after';
  final captureOnly = (Platform.environment['GB_R29_CAPTURE_ONLY'] ?? '') == '1';

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    GrassBagController.disableAutoAppUpdateCheck = true;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    GrassBagStorage.instance.resetCacheForTest();
  });

  if (!captureOnly) {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

      testWidgets(
        'GrassBagFeatureEmptyCard propagates tier & highContrast with neutral clear glass ($mode)',
        (tester) async {
          final badgeAlphas = <GrassBagGlassTier, double>{};
          final pillAlphas = <GrassBagGlassTier, double>{};

          for (final tier in GrassBagGlassTier.values) {
            await tester.pumpWidget(
              _wrapGlassApp(
                brightness: brightness,
                tier: GrassBagGlassTier.liquid, // intentionally differ to prove explicit tier propagation!
                child: Scaffold(
                  body: _VibrantContentBackdrop(
                    isDark: t.isDark,
                    child: Center(child: _sampleFeatureEmptyCard(tier)),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);

            final cardFinder = find.byType(GrassBagFeatureEmptyCard);
            final badgeSurface = find.ancestor(
              of: find.byIcon(CupertinoIcons.sparkles),
              matching: find.byType(GrassBagFresnelGlassSurface),
            );
            final actionPillSurface = find.ancestor(
              of: find.text('新建任务'),
              matching: find.byType(GrassBagFresnelGlassSurface),
            );
            final secondaryPillSurface = find.ancestor(
              of: find.text('刷新列表'),
              matching: find.byType(GrassBagFresnelGlassSurface),
            );

            final badgeDec = _surfaceDecoratedBox(tester, badgeSurface).decoration as ShapeDecoration;
            final actionDec = _surfaceDecoratedBox(tester, actionPillSurface).decoration as ShapeDecoration;
            final secondaryDec = _surfaceDecoratedBox(tester, secondaryPillSurface).decoration as ShapeDecoration;

            badgeAlphas[tier] = badgeDec.color!.a;
            pillAlphas[tier] = actionDec.color!.a;

            // Zero heavy BoxShadows in all tiers
            expect(badgeDec.shadows, isNull);
            expect(actionDec.shadows, isNull);
            expect(secondaryDec.shadows, isNull);

            final radialAuras = tester.widgetList<DecoratedBox>(
              find.descendant(of: cardFinder, matching: find.byType(DecoratedBox)),
            ).where((db) {
              final d = db.decoration;
              return d is BoxDecoration && d.gradient is RadialGradient;
            }).toList();

            if (tier == GrassBagGlassTier.solid) {
              expect(radialAuras, isEmpty, reason: 'Solid tier must disable radial glow');
              expect(_fresnelRimPaints(tester, cardFinder), isEmpty, reason: 'Solid tier must disable Fresnel rim');
              expect(badgeDec.color, equals(t.cardSolid));
              expect(actionDec.color, equals(t.cardSolid));
              expect(secondaryDec.color, equals(t.cardSolid));
              expect((badgeDec.shape as RoundedSuperellipseBorder).side.width, closeTo(0.65, 0.01));
              expect((actionDec.shape as StadiumBorder).side.width, closeTo(0.65, 0.01));
            } else {
              // Pure neutral white glass (r == g == b) with zero theme-color dirty tint
              final bc = badgeDec.color!;
              final ac = actionDec.color!;
              final sc = secondaryDec.color!;
              expect((bc.r - bc.g).abs(), lessThan(0.01));
              expect((bc.g - bc.b).abs(), lessThan(0.01));
              expect((ac.r - ac.g).abs(), lessThan(0.01));
              expect((ac.g - ac.b).abs(), lessThan(0.01));
              expect((sc.r - sc.g).abs(), lessThan(0.01));
              expect((sc.g - sc.b).abs(), lessThan(0.01));

              expect(radialAuras, hasLength(1));
              final rims = _fresnelRimPaints(tester, cardFinder);
              expect(rims, hasLength(3));
              for (final r in rims) {
                final painter = r.foregroundPainter! as GrassBagFresnelRimPainter;
                expect(painter.paintTopSheen, isFalse);
                expect(painter.frosted, equals(tier == GrassBagGlassTier.frosted));
              }
            }
          }

          expect(badgeAlphas[GrassBagGlassTier.liquid]!, lessThan(badgeAlphas[GrassBagGlassTier.frosted]!));
          expect(badgeAlphas[GrassBagGlassTier.frosted]!, lessThan(badgeAlphas[GrassBagGlassTier.solid]!));
          expect(pillAlphas[GrassBagGlassTier.liquid]!, lessThan(pillAlphas[GrassBagGlassTier.frosted]!));
          expect(pillAlphas[GrassBagGlassTier.frosted]!, lessThan(pillAlphas[GrassBagGlassTier.solid]!));

          // High contrast check
          await tester.pumpWidget(
            _wrapGlassApp(
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              highContrast: true,
              child: Scaffold(
                body: _VibrantContentBackdrop(
                  isDark: t.isDark,
                  child: Center(child: _sampleFeatureEmptyCard(GrassBagGlassTier.liquid)),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          final hcCard = find.byType(GrassBagFeatureEmptyCard);
          final hcBadge = find.ancestor(
            of: find.byIcon(CupertinoIcons.sparkles),
            matching: find.byType(GrassBagFresnelGlassSurface),
          );
          final hcBadgeDec = _surfaceDecoratedBox(tester, hcBadge).decoration as ShapeDecoration;
          expect(hcBadgeDec.color, equals(t.cardSolid));
          expect((hcBadgeDec.shape as RoundedSuperellipseBorder).side.width, greaterThanOrEqualTo(1.0));
          expect(_fresnelRimPaints(tester, hcCard), isEmpty);
          final hcAuras = tester.widgetList<DecoratedBox>(
            find.descendant(of: hcCard, matching: find.byType(DecoratedBox)),
          ).where((db) => db.decoration is BoxDecoration && (db.decoration as BoxDecoration).gradient is RadialGradient);
          expect(hcAuras, isEmpty);
        },
      );

      testWidgets(
        'ChatEmptyState removes nested badge borders & differentiates liquid/frosted/solid/highContrast ($mode)',
        (tester) async {
          tester.view.physicalSize = const Size(390, 844);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final cardAlphas = <GrassBagGlassTier, double>{};
          for (final tier in GrassBagGlassTier.values) {
            final container = ProviderContainer();
            addTearDown(container.dispose);
            final ctrl = container.read(appProvider.notifier);
            ctrl.state = _seedEmptyChatState(container.read(appProvider), tier: tier);

            await tester.pumpWidget(
              _wrapGlassApp(
                brightness: brightness,
                tier: tier,
                container: container,
                child: Scaffold(
                  body: _VibrantContentBackdrop(
                    isDark: t.isDark,
                    child: ChatEmptyState(onSuggestionTap: (_) {}),
                  ),
                ),
              ),
            );
            await tester.pump(const Duration(milliseconds: 600));
            expect(tester.takeException(), isNull);

            final suggestionIcon = find.byIcon(CupertinoIcons.folder_fill).last;
            final badgeContainer = tester.widget<Container>(
              find.ancestor(of: suggestionIcon, matching: find.byType(Container)).first,
            );
            final badgeDec = badgeContainer.decoration! as ShapeDecoration;
            final badgeSide = (badgeDec.shape as RoundedSuperellipseBorder).side;

            final cardSurface = find.ancestor(
              of: find.text('看看工作区'),
              matching: find.byType(GrassBagFresnelGlassSurface),
            ).first;
            final cardDec = _surfaceDecoratedBox(tester, cardSurface).decoration as ShapeDecoration;
            cardAlphas[tier] = cardDec.color!.a;
            expect(cardDec.shadows, isNull);

            if (tier == GrassBagGlassTier.solid) {
              expect(badgeSide.style, BorderStyle.solid);
              expect(badgeSide.width, closeTo(0.65, 0.01));
              expect(cardDec.color, equals(t.cardSolid));
              expect((cardDec.shape as RoundedSuperellipseBorder).side.width, closeTo(0.65, 0.01));
              expect(_fresnelRimPaints(tester, cardSurface), isEmpty);
            } else {
              // No box-in-box colored hard border on suggestion icon badge!
              expect(badgeSide, BorderSide.none);
              final c = cardDec.color!;
              expect((c.r - c.g).abs(), lessThan(0.01));
              expect((c.g - c.b).abs(), lessThan(0.01));
              final rims = _fresnelRimPaints(tester, cardSurface);
              expect(rims, hasLength(1));
              expect(
                (rims.single.foregroundPainter! as GrassBagFresnelRimPainter).frosted,
                equals(tier == GrassBagGlassTier.frosted),
              );
            }
          }

          expect(cardAlphas[GrassBagGlassTier.liquid]!, lessThan(cardAlphas[GrassBagGlassTier.frosted]!));
          expect(cardAlphas[GrassBagGlassTier.frosted]!, lessThan(cardAlphas[GrassBagGlassTier.solid]!));

          // High contrast
          final hcContainer = ProviderContainer();
          addTearDown(hcContainer.dispose);
          final hcCtrl = hcContainer.read(appProvider.notifier);
          hcCtrl.state = _seedEmptyChatState(hcContainer.read(appProvider), tier: GrassBagGlassTier.liquid);
          await tester.pumpWidget(
            _wrapGlassApp(
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              highContrast: true,
              container: hcContainer,
              child: Scaffold(
                body: _VibrantContentBackdrop(
                  isDark: t.isDark,
                  child: ChatEmptyState(onSuggestionTap: (_) {}),
                ),
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 600));
          expect(tester.takeException(), isNull);
          final hcBadge = tester.widget<Container>(
            find.ancestor(
              of: find.byIcon(CupertinoIcons.folder_fill).last,
              matching: find.byType(Container),
            ).first,
          );
          final hcBadgeSide = ((hcBadge.decoration! as ShapeDecoration).shape as RoundedSuperellipseBorder).side;
          expect(hcBadgeSide.style, BorderStyle.solid);
          expect(hcBadgeSide.width, greaterThanOrEqualTo(1.0));
          final hcCardContainer = tester.widget<Container>(
            find.ancestor(of: find.text('看看工作区'), matching: find.byType(Container)).first,
          );
          final hcCardDec = hcCardContainer.decoration! as ShapeDecoration;
          expect(hcCardDec.color, equals(t.cardSolid));
          expect((hcCardDec.shape as RoundedSuperellipseBorder).side.width, greaterThanOrEqualTo(1.0));
        },
      );

      testWidgets(
        '_ChatLoadingSkeleton adapts across liquid/frosted/solid/highContrast with no shadow, tilt, or dirty tint ($mode)',
        (tester) async {
          tester.view.physicalSize = const Size(390, 844);
          tester.view.devicePixelRatio = 1.0;
          tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
          tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
          addTearDown(tester.view.reset);

          final userBaseAlphas = <GrassBagGlassTier, double>{};
          for (final tier in GrassBagGlassTier.values) {
            final container = ProviderContainer();
            final ctrl = container.read(appProvider.notifier);
            ctrl.state = _seedColdLoadingState(container.read(appProvider), tier: tier);

            await tester.pumpWidget(
              _wrapGlassApp(
                brightness: brightness,
                tier: tier,
                container: container,
                child: const GrassBagShell(),
              ),
            );
            await tester.pump(const Duration(milliseconds: 220));
            await tester.pump(const Duration(milliseconds: 560));
            expect(tester.takeException(), isNull);

            final stageFinder = find.byKey(const ValueKey('loading-chat-stage'));
            expect(stageFinder, findsOneWidget);

            final containers = tester.widgetList<Container>(
              find.descendant(of: stageFinder, matching: find.byType(Container)),
            );
            int userCount = 0;
            int sweepCount = 0;
            for (final c in containers) {
              final dec = c.decoration;
              if (dec is! ShapeDecoration) continue;
              expect(dec.shadows, isNull, reason: 'Skeleton must have zero BoxShadow');
              if (dec.shape is RoundedSuperellipseBorder &&
                  (c.constraints?.maxHeight == 40 || c.constraints?.maxHeight == 36)) {
                userCount++;
                if (tier == GrassBagGlassTier.solid) {
                  expect(dec.gradient, isNull, reason: 'Solid skeleton must have zero shimmer gradient');
                  expect((dec.shape as RoundedSuperellipseBorder).side.width, closeTo(0.65, 0.01));
                  userBaseAlphas[tier] = dec.color!.a;
                } else {
                  if (dec.gradient is LinearGradient) {
                    sweepCount++;
                    final g = dec.gradient! as LinearGradient;
                    // Strictly horizontal sweep (zero diagonal tilt!)
                    expect((g.begin as Alignment).y, closeTo(0.0, 0.001));
                    expect((g.end as Alignment).y, closeTo(0.0, 0.001));
                    // Neutral white glass (zero t.primary tint!)
                    for (final col in g.colors) {
                      expect((col.r - col.g).abs(), lessThan(0.01));
                      expect((col.g - col.b).abs(), lessThan(0.01));
                    }
                    userBaseAlphas[tier] = g.colors.first.a;
                  }
                }
              }
            }
            expect(userCount, 2);
            if (tier == GrassBagGlassTier.solid) {
              expect(sweepCount, 0);
              expect(_fresnelRimPaints(tester, stageFinder), isEmpty);
              final spinner = tester.widget<CupertinoActivityIndicator>(
                find.descendant(of: stageFinder, matching: find.byType(CupertinoActivityIndicator)),
              );
              expect(spinner.animating, isFalse);
            } else {
              expect(sweepCount, greaterThan(0));
              final rims = _fresnelRimPaints(tester, stageFinder);
              expect(rims, isNotEmpty);
              for (final r in rims) {
                final painter = r.foregroundPainter! as GrassBagFresnelRimPainter;
                expect(painter.paintTopSheen, isFalse);
                expect(painter.frosted, equals(tier == GrassBagGlassTier.frosted));
              }
            }

            await tester.pumpWidget(const SizedBox.shrink());
            container.dispose();
            await tester.pump(const Duration(milliseconds: 200));
          }

          expect(userBaseAlphas[GrassBagGlassTier.liquid]!, lessThan(userBaseAlphas[GrassBagGlassTier.frosted]!));
          expect(userBaseAlphas[GrassBagGlassTier.frosted]!, lessThan(userBaseAlphas[GrassBagGlassTier.solid]!));

          // High contrast skeleton
          final hcContainer = ProviderContainer();
          final hcCtrl = hcContainer.read(appProvider.notifier);
          hcCtrl.state = _seedColdLoadingState(hcContainer.read(appProvider), tier: GrassBagGlassTier.liquid);
          await tester.pumpWidget(
            _wrapGlassApp(
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              highContrast: true,
              container: hcContainer,
              child: const GrassBagShell(),
            ),
          );
          await tester.pump(const Duration(milliseconds: 300));
          final hcStage = find.byKey(const ValueKey('loading-chat-stage'));
          expect(_fresnelRimPaints(tester, hcStage), isEmpty);
          final hcContainers = tester.widgetList<Container>(
            find.descendant(of: hcStage, matching: find.byType(Container)),
          );
          int hcBubbles = 0;
          for (final c in hcContainers) {
            final dec = c.decoration;
            if (dec is ShapeDecoration &&
                dec.shape is RoundedSuperellipseBorder &&
                (c.constraints?.maxHeight == 40 || c.constraints?.maxHeight == 36)) {
              hcBubbles++;
              expect(dec.gradient, isNull);
              expect(dec.shadows, isNull);
              expect((dec.shape as RoundedSuperellipseBorder).side.width, greaterThanOrEqualTo(1.0));
            }
          }
          expect(hcBubbles, 2);
          await tester.pumpWidget(const SizedBox.shrink());
          hcContainer.dispose();
          await tester.pump(const Duration(milliseconds: 200));
        },
      );
    }
  }

  testWidgets('capture comparison screenshots when GB_R29_SHOT_DIR is set', (tester) async {
    if (shotDir.isEmpty) return;
    await tester.runAsync(_loadRealFontsIfAvailable);

    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      final isDark = brightness == Brightness.dark;

      // 1. Feature empty state across 3 tiers side by side
      tester.view.physicalSize = const Size(1060, 400);
      tester.view.devicePixelRatio = 1.0;
      final fk = GlobalKey();
      await tester.pumpWidget(
        _wrapGlassApp(
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          realFonts: true,
          child: RepaintBoundary(
            key: fk,
            child: Material(
              type: MaterialType.transparency,
              child: _VibrantContentBackdrop(
                isDark: isDark,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
                  child: Row(
                    children: [
                      for (final (tier, label) in [
                        (GrassBagGlassTier.liquid, '液态 · Liquid'),
                        (GrassBagGlassTier.frosted, '雾面 · Frosted'),
                        (GrassBagGlassTier.solid, '实色 · Solid'),
                      ])
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                            child: Column(
                              children: [
                                Text(
                                  label,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: isDark ? Colors.white70 : const Color(0xFF1E293B),
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Expanded(
                                  child: GrassBagGlassTierScope(
                                    tier: tier,
                                    child: Center(child: _sampleFeatureEmptyCard(tier)),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await _savePng(tester, fk, '$shotDir/${shotPrefix}_feature_empty_$mode.png');

      // 2. Chat empty state (3 tiers side by side)
      tester.view.physicalSize = const Size(1170, 620);
      final ck = GlobalKey();
      final emptyItems = <(GrassBagGlassTier, String, ProviderContainer)>[];
      for (final (tier, label) in [
        (GrassBagGlassTier.liquid, '聊天空态 · 液态'),
        (GrassBagGlassTier.frosted, '聊天空态 · 雾面'),
        (GrassBagGlassTier.solid, '聊天空态 · 实色'),
      ]) {
        final c = ProviderContainer();
        c.read(appProvider.notifier).state =
            _seedEmptyChatState(c.read(appProvider), tier: tier);
        emptyItems.add((tier, label, c));
      }
      await tester.pumpWidget(
        _wrapGlassApp(
          brightness: brightness,
          tier: GrassBagGlassTier.liquid,
          realFonts: true,
          child: RepaintBoundary(
            key: ck,
            child: Material(
              type: MaterialType.transparency,
              child: _VibrantContentBackdrop(
                isDark: isDark,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                  child: Row(
                    children: [
                      for (final (tier, label, c) in emptyItems)
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 6),
                            child: Column(
                              children: [
                                Text(
                                  label,
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: isDark ? Colors.white70 : const Color(0xFF1E293B),
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Expanded(
                                  child: UncontrolledProviderScope(
                                    container: c,
                                    child: GrassBagGlassTierScope(
                                      tier: tier,
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(22),
                                        child: ChatEmptyState(
                                          availableHeight: 500,
                                          onSuggestionTap: (_) {},
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 600));
      await _savePng(tester, ck, '$shotDir/${shotPrefix}_chat_empty_$mode.png');
      await tester.pumpWidget(const SizedBox.shrink());
      for (final (_, _, c) in emptyItems) {
        c.dispose();
      }
      await tester.pump(const Duration(milliseconds: 100));

      // 3. Cold-load skeleton (liquid, frosted, solid)
      tester.view.physicalSize = const Size(390, 740);
      tester.view.viewPadding = const FakeViewPadding(top: 44, bottom: 34);
      tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
      for (final tier in GrassBagGlassTier.values) {
        final sk = GlobalKey();
        final sc = ProviderContainer();
        sc.read(appProvider.notifier).state =
            _seedColdLoadingState(sc.read(appProvider), tier: tier);
        await tester.pumpWidget(
          _wrapGlassApp(
            brightness: brightness,
            tier: tier,
            realFonts: true,
            container: sc,
            child: RepaintBoundary(
              key: sk,
              child: const GrassBagShell(),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 220));
        await tester.pump(const Duration(milliseconds: 560));
        await _savePng(tester, sk, '$shotDir/${shotPrefix}_skeleton_${tier.name}_$mode.png');
        await tester.pumpWidget(const SizedBox.shrink());
        sc.dispose();
        await tester.pump(const Duration(milliseconds: 150));
      }
    }
    tester.view.reset();
  });
}
