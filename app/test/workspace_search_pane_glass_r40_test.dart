import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/data/grassbag_storage.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/detail/workspace_search_pane.dart';
import 'package:grassbag/ui_adapter/ui_adapter.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

bool _fontsLoaded = false;

Future<void> _loadRealFontsIfAvailable() async {
  if (_fontsLoaded) return;
  _fontsLoaded = true;

  Future<void> loadSingle(String family, List<String> paths) async {
    final loader = FontLoader(family);
    var added = false;
    for (final p in paths) {
      final f = File(p);
      if (!f.existsSync()) continue;
      try {
        final bytes = await f.readAsBytes();
        loader.addFont(Future<ByteData>.value(ByteData.sublistView(bytes)));
        added = true;
      } catch (_) {}
    }
    if (added) {
      try {
        await loader.load();
      } catch (_) {}
    }
  }

  const sansWithCjk = [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ];
  const monoWithCjk = [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ];
  await loadSingle('SFPro', sansWithCjk);
  await loadSingle('.SF Pro Text', sansWithCjk);
  await loadSingle('.SF UI Text', sansWithCjk);
  await loadSingle('.AppleSystemUIFont', sansWithCjk);
  await loadSingle('CupertinoSystemText', sansWithCjk);
  await loadSingle('CupertinoSystemDisplay', sansWithCjk);
  await loadSingle('FlutterTest', sansWithCjk);
  await loadSingle('Roboto', sansWithCjk);
  await loadSingle('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await loadSingle('SF Mono', monoWithCjk);
  await loadSingle('SFMono', monoWithCjk);
  await loadSingle('monospace', monoWithCjk);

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
              await loadSingle(
                'packages/cupertino_icons/CupertinoIcons',
                [ttf],
              );
              await loadSingle('CupertinoIcons', [ttf]);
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
      await loadSingle('MaterialIcons', [p]);
      break;
    }
  }
}

WorkspaceSearchResult _sampleSearchResult() => const WorkspaceSearchResult(
      ok: true,
      query: 'glassTier',
      engine: 'rg',
      matches: [
        WorkspaceSearchMatch(
          path: 'app/lib/ui/detail/workspace_search_pane.dart',
          line: 729,
          column: 25,
          text: 'final ambientTier = resolveAmbientGlassTier(context);',
          submatches: [
            WorkspaceSearchSubmatch(match: 'GlassTier', start: 34, end: 43),
          ],
        ),
        WorkspaceSearchMatch(
          path: 'app/lib/ui/detail/workspace_search_pane.dart',
          line: 1334,
          column: 19,
          text: 'final isSolid = ambientTier == GrassBagGlassTier.solid;',
          submatches: [
            WorkspaceSearchSubmatch(match: 'GlassTier', start: 39, end: 48),
          ],
        ),
        WorkspaceSearchMatch(
          path: 'app/lib/ui/detail/checkpoint_diff_sheet.dart',
          line: 896,
          column: 15,
          text: 'final useSolid = isSolid || reduceTransparency;',
          submatches: [
            WorkspaceSearchSubmatch(match: 'useSolid', start: 6, end: 14),
          ],
        ),
      ],
      totalMatches: 3,
      truncated: false,
      durationMs: 9,
    );

Capabilities _readyCaps() => Capabilities.fromJson({
      'v': 1,
      'bootId': 'boot-r40-b2',
      'capabilities': {
        'workspaceSearch': true,
      },
      'domains': {
        'files': {
          'ok': true,
          'features': ['browse'],
        },
        'search': {'ok': true},
        'workspace': {'ok': true},
      },
    });

GrassBagController _makeController({required GrassBagGlassTier tier}) {
  final ctrl = GrassBagController();
  const session = ChatSessionItem(
    id: 'sess-r40-b2',
    title: 'R40-B2 工作区搜索玻璃精修',
    group: '今天',
    cwd: '/Users/dev/projects/grassbag',
  );
  final host = ctrl.state.localHost.copyWith(
    online: true,
    bridged: true,
    directMode: false,
  );
  // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
  ctrl.state = ctrl.state.copyWith(
    onboardingCompleted: true,
    connectionPhase: ConnectionPhase.connected,
    glassTier: tier,
    isTemporaryChat: false,
    hosts: [host],
    sessions: const [session],
    activeSessionId: session.id,
    activeWorkspace: '/Users/dev/projects/grassbag',
    liveCapabilities: _readyCaps(),
  );
  return ctrl;
}

Widget _wrapHarness(
  Widget child, {
  required ProviderContainer container,
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
  bool reduceTransparency = false,
  GlobalKey? boundaryKey,
}) {
  final captureRealFonts =
      (Platform.environment['GB_R40_CAPTURE_DIR'] ?? '').trim().isNotEmpty;
  final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
  final base = tokens.toMaterialTheme();
  final theme = captureRealFonts
      ? base.copyWith(
          cupertinoOverrideTheme: CupertinoThemeData(
            brightness: brightness,
            textTheme: CupertinoTextThemeData(
              textStyle: TextStyle(
                fontFamily: 'SFPro',
                fontFamilyFallback: const ['HiraginoSansGB'],
                color: tokens.text,
              ),
            ),
          ),
          textTheme: base.textTheme.apply(
            fontFamily: 'SFPro',
            fontFamilyFallback: const ['HiraginoSansGB'],
          ),
          primaryTextTheme: base.primaryTextTheme.apply(
            fontFamily: 'SFPro',
            fontFamilyFallback: const ['HiraginoSansGB'],
          ),
        )
      : base;

  final backdrop = Stack(
    fit: StackFit.expand,
    children: [
      DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: brightness == Brightness.dark
                ? const [
                    Color(0xFF0A0A0B),
                    Color(0xFF131316),
                    Color(0xFF0C0C0E),
                  ]
                : const [
                    Color(0xFFF0F1F3),
                    Color(0xFFF7F7F8),
                    Color(0xFFECEEF1),
                  ],
          ),
        ),
      ),
      Positioned(
        top: -28,
        right: -24,
        child: Container(
          width: 220,
          height: 220,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [
                tokens.primary.withValues(
                  alpha: brightness == Brightness.dark ? 0.14 : 0.13,
                ),
                Colors.transparent,
              ],
            ),
          ),
        ),
      ),
      Positioned(
        bottom: 40,
        left: -36,
        child: Container(
          width: 240,
          height: 240,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [
                tokens.ok.withValues(
                  alpha: brightness == Brightness.dark ? 0.08 : 0.09,
                ),
                Colors.transparent,
              ],
            ),
          ),
        ),
      ),
      SafeArea(child: child),
    ],
  );

  final app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: theme,
    builder: (context, inner) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        disableAnimations: true,
        highContrast: highContrast,
      ),
      child: GrassBagGlassTierScope(
        tier: tier,
        child: GlassAccessibilityScope(
          reduceTransparency: reduceTransparency,
          child: inner ?? const SizedBox.shrink(),
        ),
      ),
    ),
    home: Scaffold(
      backgroundColor: brightness == Brightness.dark
          ? const Color(0xFF0A0A0B)
          : const Color(0xFFF3F4F6),
      body: GrassBagGlassPage(child: backdrop),
    ),
  );

  final wrapped = UncontrolledProviderScope(
    container: container,
    child: GrassBagUiAdapterScope(
      backend: FlutterImpellerUiBackend.instance,
      child: app,
    ),
  );
  return boundaryKey != null
      ? RepaintBoundary(key: boundaryKey, child: wrapped)
      : wrapped;
}

void _expectPureNeutral(Color color, {required String label}) {
  expect(
    (color.r - color.g).abs(),
    lessThan(0.002),
    reason: '$label expected neutral R==G, got $color',
  );
  expect(
    (color.g - color.b).abs(),
    lessThan(0.002),
    reason: '$label expected neutral G==B, got $color',
  );
}

ShapeDecoration _findShapeDecoration(WidgetTester tester, Key key) {
  final finder = find.byKey(key);
  expect(finder, findsOneWidget);
  final widget = tester.widget(finder);
  if (widget is DecoratedBox && widget.decoration is ShapeDecoration) {
    return widget.decoration as ShapeDecoration;
  }
  if (widget is Container && widget.decoration is ShapeDecoration) {
    return widget.decoration! as ShapeDecoration;
  }
  final desc = find.descendant(
    of: finder,
    matching: find.byWidgetPredicate(
      (w) =>
          (w is DecoratedBox && w.decoration is ShapeDecoration) ||
          (w is Container && w.decoration is ShapeDecoration),
    ),
  );
  expect(desc, findsWidgets, reason: 'No ShapeDecoration found inside $key');
  final inner = tester.widget(desc.first);
  return (inner is DecoratedBox
      ? inner.decoration
      : (inner as Container).decoration!) as ShapeDecoration;
}

Future<void> _pumpSearchPane(
  WidgetTester tester, {
  required ProviderContainer container,
  required Brightness brightness,
  required GrassBagGlassTier tier,
  bool highContrast = false,
  bool reduceTransparency = false,
  bool initialCaseSensitive = false,
  bool initialShowGlob = true,
  ValueChanged<WorkspaceSearchMatch>? onOpenMatch,
  GlobalKey? boundaryKey,
}) async {
  await tester.pumpWidget(
    _wrapHarness(
      Padding(
        padding: const EdgeInsets.all(14),
        child: WorkspaceSearchPane(
          initialQuery: 'glassTier',
          initialCaseSensitive: initialCaseSensitive,
          initialShowGlob: initialShowGlob,
          debounceDuration: Duration.zero,
          animateLoadingIndicator: false,
          onOpenMatch: onOpenMatch ?? (_) {},
          searchExecutor: ({
            required workspaceId,
            required query,
            required regex,
            required caseSensitive,
            glob,
            maxResults,
            path,
            sessionId,
            required cancelSignal,
          }) async =>
              _sampleSearchResult(),
        ),
      ),
      container: container,
      brightness: brightness,
      tier: tier,
      highContrast: highContrast,
      reduceTransparency: reduceTransparency,
      boundaryKey: boundaryKey,
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
}

Future<void> _maybeCapture(
  WidgetTester tester,
  GlobalKey key,
  String filename,
) async {
  final dir = Platform.environment['GB_R40_CAPTURE_DIR']?.trim() ?? '';
  if (dir.isEmpty) return;
  await tester.runAsync(() async {
    final boundary =
        key.currentContext?.findRenderObject() as RenderRepaintBoundary?;
    if (boundary == null) return;
    final img = await boundary.toImage(pixelRatio: 2.0);
    final data = await img.toByteData(format: ui.ImageByteFormat.png);
    img.dispose();
    if (data == null) return;
    final outDir = Directory(dir);
    if (!outDir.existsSync()) outDir.createSync(recursive: true);
    await File('${outDir.path}/$filename')
        .writeAsBytes(data.buffer.asUint8List(), flush: true);
  });
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    if ((Platform.environment['GB_R40_CAPTURE_DIR'] ?? '').trim().isNotEmpty) {
      await _loadRealFontsIfAvailable();
    }
  });

  group('R40-B2 WorkspaceSearchPane neutral tokens & zero 0E1E32', () {
    test('source file contains zero hardcoded 0E1E32 cool blue-grey values', () {
      final src =
          File('lib/ui/detail/workspace_search_pane.dart').readAsStringSync();
      expect(
        src.toUpperCase().contains('0E1E32'),
        isFalse,
        reason: 'workspace_search_pane.dart must not contain hardcoded 0E1E32',
      );
      expect(
        src.contains('GlassAccessibilityData.of(context).reduceTransparency'),
        isTrue,
      );
    });

    for (final tier in GrassBagGlassTier.values) {
      testWidgets(
        'light mode headerBg, gutterBg, and dividers are pure neutral (${tier.name})',
        (tester) async {
          tester.view.physicalSize = const Size(420, 860);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final ctrl = _makeController(tier: tier);
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          await _pumpSearchPane(
            tester,
            container: container,
            brightness: Brightness.light,
            tier: tier,
          );

          final groupFinder = find.byKey(
            const ValueKey(
              'workspace-search-group-app/lib/ui/detail/workspace_search_pane.dart',
            ),
          );
          expect(groupFinder, findsOneWidget);

          // File header Container holds headerBg (+ optional bottom border).
          final headerContainer = tester
              .widgetList<Container>(
                find.descendant(
                  of: groupFinder,
                  matching: find.byType(Container),
                ),
              )
              .firstWhere(
                (c) =>
                    c.decoration is BoxDecoration &&
                    (c.decoration! as BoxDecoration).color != null &&
                    c.padding == const EdgeInsets.fromLTRB(12, 9, 10, 9),
              );
          final headerDec = headerContainer.decoration! as BoxDecoration;
          _expectPureNeutral(
            headerDec.color!,
            label: 'headerBg (${tier.name})',
          );

          // Gutter Container holds gutterBg (+ optional right border).
          final gutterContainer = tester
              .widgetList<Container>(
                find.ancestor(
                  of: find.byKey(const ValueKey('search-gutter-line-729')),
                  matching: find.byType(Container),
                ),
              )
              .firstWhere((c) => c.decoration is BoxDecoration);
          final gutterDec = gutterContainer.decoration! as BoxDecoration;
          _expectPureNeutral(
            gutterDec.color!,
            label: 'gutterBg (${tier.name})',
          );

          // Divider color in non-solid tiers must be pure neutral black alpha.
          final divider = tester.widget<Divider>(
            find
                .descendant(of: groupFinder, matching: find.byType(Divider))
                .first,
          );
          if (tier != GrassBagGlassTier.solid) {
            _expectPureNeutral(
              divider.color!,
              label: 'dividerColor (${tier.name})',
            );
            expect(divider.thickness, closeTo(0.5, 0.01));
          } else {
            final tokens =
                GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
            expect(divider.color, equals(tokens.sep));
            expect(divider.thickness, closeTo(0.5, 0.01));
          }

          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(seconds: 1));
        },
      );
    }
  });

  group('R40-B2 reduceTransparency & highContrast three-tier degradation', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.frosted]) {
        testWidgets(
          'reduceTransparency routes keycaps, glob, card, count pill, and match rows to solid ($mode/${tier.name})',
          (tester) async {
            tester.view.physicalSize = const Size(420, 860);
            tester.view.devicePixelRatio = 1.0;
            addTearDown(tester.view.reset);

            final ctrl = _makeController(tier: tier);
            final container = ProviderContainer(
              overrides: [appProvider.overrideWith((_) => ctrl)],
            );
            final tokens =
                GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

            await _pumpSearchPane(
              tester,
              container: container,
              brightness: brightness,
              tier: tier,
              reduceTransparency: true,
              initialCaseSensitive: true,
            );

            // 1. Glob field degrades to opaque Container without Fresnel glass.
            final globFinder =
                find.byKey(const ValueKey('workspace-search-glob-field'));
            expect(tester.widget(globFinder), isA<Container>());
            final globDec =
                (tester.widget<Container>(globFinder).decoration! as ShapeDecoration);
            expect(globDec.color, equals(tokens.isDark ? tokens.fill2 : tokens.fill1));
            expect(
              (globDec.shape as RoundedSuperellipseBorder).side,
              BorderSide.none,
            );

            // 2. All filter keycaps degrade to opaque Container without Fresnel glass.
            for (final keyName in const [
              'workspace-search-toggle-case',
              'workspace-search-toggle-regex',
              'workspace-search-toggle-glob',
            ]) {
              final keycapFinder = find.byKey(ValueKey(keyName));
              expect(
                find.descendant(
                  of: keycapFinder,
                  matching: find.byType(GrassBagFresnelGlassSurface),
                ),
                findsNothing,
                reason: '$keyName should degrade to solid under reduceTransparency',
              );
              final dec = _findShapeDecoration(tester, ValueKey(keyName));
              expect(dec.shape, isA<StadiumBorder>());
              expect((dec.shape as StadiumBorder).side, BorderSide.none);
            }

            // 3. Group card degrades to opaque Container (t.cardSolid) with no Fresnel glass.
            final groupKey = const ValueKey(
              'workspace-search-group-app/lib/ui/detail/workspace_search_pane.dart',
            );
            final groupWidget = tester.widget(find.byKey(groupKey));
            expect(groupWidget, isA<Container>());
            final groupDec =
                (groupWidget as Container).decoration! as ShapeDecoration;
            expect(groupDec.color, equals(tokens.cardSolid));
            expect(
              find.descendant(
                of: find.byKey(groupKey),
                matching: find.byType(GrassBagFresnelGlassSurface),
              ),
              findsNothing,
            );
            final cardSide = (groupDec.shape as RoundedSuperellipseBorder).side;
            expect(cardSide.color, equals(tokens.sep));
            expect(cardSide.width, closeTo(0.5, 0.01));

            // 4. Match row gutter shows crisp 0.5px t.sep rule even when requested tier is liquid.
            final gutterContainer = tester
                .widgetList<Container>(
                  find.ancestor(
                    of: find.byKey(const ValueKey('search-gutter-line-729')),
                    matching: find.byType(Container),
                  ),
                )
                .firstWhere((c) => c.decoration is BoxDecoration);
            final gutterBorder =
                (gutterContainer.decoration! as BoxDecoration).border! as Border;
            expect(gutterBorder.right.color, equals(tokens.sep));
            expect(gutterBorder.right.width, closeTo(0.5, 0.01));

            // 5. Match highlight uses solid-tier alpha (0.28 dark / 0.18 light).
            final expectedHighlight = tokens.isDark
                ? tokens.primaryHi.withValues(alpha: 0.28)
                : tokens.primary.withValues(alpha: 0.18);
            final matchHighlight = tester
                .widgetList<Container>(
                  find.descendant(
                    of: find.byKey(groupKey),
                    matching: find.byType(Container),
                  ),
                )
                .firstWhere(
                  (c) =>
                      c.decoration is BoxDecoration &&
                      (c.decoration! as BoxDecoration).color == expectedHighlight,
                );
            expect((matchHighlight.decoration! as BoxDecoration).border, isNull);

            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox.shrink());
            container.dispose();
            await tester.pump(const Duration(seconds: 1));
          },
        );
      }

      testWidgets(
        'highContrast retains crisp 1.0px t.sepStrong borders and dividers ($mode)',
        (tester) async {
          tester.view.physicalSize = const Size(420, 860);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final ctrl = _makeController(tier: GrassBagGlassTier.liquid);
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          final tokens =
              GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

          await _pumpSearchPane(
            tester,
            container: container,
            brightness: brightness,
            tier: GrassBagGlassTier.liquid,
            highContrast: true,
            reduceTransparency: true,
          );

          final globSide = (_findShapeDecoration(
            tester,
            const ValueKey('workspace-search-glob-field'),
          ).shape as RoundedSuperellipseBorder)
              .side;
          expect(globSide.color, equals(tokens.sepStrong));
          expect(globSide.width, closeTo(1.0, 0.01));

          final regexSide = (_findShapeDecoration(
            tester,
            const ValueKey('workspace-search-toggle-regex'),
          ).shape as StadiumBorder)
              .side;
          expect(regexSide.color, equals(tokens.sepStrong));
          expect(regexSide.width, closeTo(1.0, 0.01));

          final groupKey = const ValueKey(
            'workspace-search-group-app/lib/ui/detail/workspace_search_pane.dart',
          );
          final groupSide =
              (_findShapeDecoration(tester, groupKey).shape
                      as RoundedSuperellipseBorder)
                  .side;
          expect(groupSide.color, equals(tokens.sepStrong));
          expect(groupSide.width, closeTo(1.0, 0.01));

          final headerContainer = tester
              .widgetList<Container>(
                find.descendant(
                  of: find.byKey(groupKey),
                  matching: find.byType(Container),
                ),
              )
              .firstWhere(
                (c) =>
                    c.decoration is BoxDecoration &&
                    c.padding == const EdgeInsets.fromLTRB(12, 9, 10, 9),
              );
          final headerBorder =
              (headerContainer.decoration! as BoxDecoration).border! as Border;
          expect(headerBorder.bottom.color, equals(tokens.sepStrong));
          expect(headerBorder.bottom.width, closeTo(1.0, 0.01));

          final divider = tester.widget<Divider>(
            find
                .descendant(
                  of: find.byKey(groupKey),
                  matching: find.byType(Divider),
                )
                .first,
          );
          expect(divider.color, equals(tokens.sepStrong));
          expect(divider.thickness, closeTo(1.0, 0.01));

          final gutterContainer = tester
              .widgetList<Container>(
                find.ancestor(
                  of: find.byKey(const ValueKey('search-gutter-line-729')),
                  matching: find.byType(Container),
                ),
              )
              .firstWhere((c) => c.decoration is BoxDecoration);
          final gutterBorder =
              (gutterContainer.decoration! as BoxDecoration).border! as Border;
          expect(gutterBorder.right.color, equals(tokens.sepStrong));
          expect(gutterBorder.right.width, closeTo(1.0, 0.01));

          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(seconds: 1));
        },
      );
    }

    testWidgets('collapse toggle and match tap work cleanly under solid tier',
        (tester) async {
      tester.view.physicalSize = const Size(420, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      WorkspaceSearchMatch? opened;
      final ctrl = _makeController(tier: GrassBagGlassTier.liquid);
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );

      await _pumpSearchPane(
        tester,
        container: container,
        brightness: Brightness.light,
        tier: GrassBagGlassTier.liquid,
        reduceTransparency: true,
        onOpenMatch: (m) => opened = m,
      );

      final matchKey = const ValueKey(
        'workspace-search-match-app/lib/ui/detail/workspace_search_pane.dart:729',
      );
      expect(find.byKey(matchKey), findsOneWidget);
      await tester.tap(find.byKey(matchKey));
      await tester.pump();
      expect(opened?.line, equals(729));

      await tester.tap(find.text('workspace_search_pane.dart'));
      await tester.pump();
      expect(find.byKey(matchKey), findsNothing);

      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 1));
    });
  });

  testWidgets('capture R40-B2 2x before/after panels', (tester) async {
    final dir = Platform.environment['GB_R40_CAPTURE_DIR']?.trim() ?? '';
    final phase = Platform.environment['GB_R40_PHASE']?.trim() ?? 'after';
    if (dir.isEmpty) return;

    tester.view.physicalSize = const Size(420, 560);
    tester.view.devicePixelRatio = 1.0;
    tester.view.viewPadding = const FakeViewPadding(top: 12, bottom: 12);
    tester.view.padding = const FakeViewPadding(top: 12, bottom: 12);
    addTearDown(tester.view.reset);

    final scenarios = [
      (
        name: 'light_liquid',
        brightness: Brightness.light,
        tier: GrassBagGlassTier.liquid,
        highContrast: false,
        reduceTransparency: false,
        label: '浅色 · Liquid 液态玻璃',
      ),
      (
        name: 'dark_liquid',
        brightness: Brightness.dark,
        tier: GrassBagGlassTier.liquid,
        highContrast: false,
        reduceTransparency: false,
        label: '深色 · Liquid 液态玻璃',
      ),
      (
        name: 'light_a11y',
        brightness: Brightness.light,
        tier: GrassBagGlassTier.liquid,
        highContrast: true,
        reduceTransparency: true,
        label: '浅色 · 无障碍高对比 + 降低透明度',
      ),
      (
        name: 'dark_a11y',
        brightness: Brightness.dark,
        tier: GrassBagGlassTier.liquid,
        highContrast: true,
        reduceTransparency: true,
        label: '深色 · 无障碍高对比 + 降低透明度',
      ),
    ];

    for (final s in scenarios) {
      final ctrl = _makeController(tier: s.tier);
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      final key = GlobalKey();
      final t = GrassBagTokens.resolve(GrassBagAccent.teal, s.brightness);

      // Pump a clean labeled frame around the pane.
      await tester.pumpWidget(
        _wrapHarness(
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
            child: SingleChildScrollView(
              physics: const NeverScrollableScrollPhysics(),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(left: 2, bottom: 8),
                    child: Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2.5,
                          ),
                          decoration: BoxDecoration(
                            color: phase == 'before'
                                ? t.warn.withValues(alpha: t.isDark ? 0.24 : 0.16)
                                : t.ok.withValues(alpha: t.isDark ? 0.24 : 0.16),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            phase == 'before' ? '改前' : '改后',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: phase == 'before' ? t.warn : t.ok,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            s.label,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: t.text,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  WorkspaceSearchPane(
                    initialQuery: 'glassTier',
                    initialCaseSensitive: true,
                    initialShowGlob: true,
                    debounceDuration: Duration.zero,
                    animateLoadingIndicator: false,
                    onOpenMatch: (_) {},
                    searchExecutor: ({
                      required workspaceId,
                      required query,
                      required regex,
                      required caseSensitive,
                      glob,
                      maxResults,
                      path,
                      sessionId,
                      required cancelSignal,
                    }) async =>
                        _sampleSearchResult(),
                  ),
                ],
              ),
            ),
          ),
          container: container,
          brightness: s.brightness,
          tier: s.tier,
          highContrast: s.highContrast,
          reduceTransparency: s.reduceTransparency,
          boundaryKey: key,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await _maybeCapture(tester, key, '${phase}_${s.name}.png');
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump(const Duration(seconds: 1));
    }
  });
}
