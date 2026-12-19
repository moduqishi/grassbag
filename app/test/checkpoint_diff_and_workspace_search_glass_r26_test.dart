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
import 'package:grassbag/ui/common/grassbag_sheets.dart';
import 'package:grassbag/ui/detail/checkpoint_diff_sheet.dart';
import 'package:grassbag/ui/detail/workspace_search_pane.dart';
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
          loader.addFont(
            Future<ByteData>.value(ByteData.sublistView(await f.readAsBytes())),
          );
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

  const sansWithCjk = [
    '/System/Library/Fonts/SFNS.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
  ];
  await tryLoad('SFPro', sansWithCjk);
  await tryLoad('.SF Pro Text', sansWithCjk);
  await tryLoad('.SF UI Text', sansWithCjk);
  await tryLoad('HiraginoSansGB', [
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
    '/System/Library/Fonts/STHeiti Medium.ttc',
    '/System/Library/Fonts/Supplemental/Arial Unicode.ttf',
  ]);
  await tryLoad('FlutterTest', sansWithCjk);
  await tryLoad('Roboto', sansWithCjk);
  await tryLoad('.AppleSystemUIFont', sansWithCjk);
  await tryLoad('CupertinoSystemText', sansWithCjk);
  await tryLoad('CupertinoSystemDisplay', sansWithCjk);
  await tryLoad('SF Mono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('SFMono', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  await tryLoad('monospace', [
    '/System/Library/Fonts/SFNSMono.ttf',
    '/System/Library/Fonts/Hiragino Sans GB.ttc',
  ]);
  final pubCache = Directory(
    '${Platform.environment['HOME'] ?? ''}/.pub-cache/hosted/pub.dev',
  );
  if (pubCache.existsSync()) {
    for (final entry in pubCache.listSync()) {
      if (entry is Directory && entry.path.contains('cupertino_icons-')) {
        final ttf = '${entry.path}/assets/CupertinoIcons.ttf';
        if (File(ttf).existsSync()) {
          await tryLoad('packages/cupertino_icons/CupertinoIcons', [ttf]);
          await tryLoad('CupertinoIcons', [ttf]);
          break;
        }
      }
    }
  }
}

const _sampleCheckpoint = CheckpointSummary(
  id: 'ckpt-r26-b1-001',
  label: '重构液态玻璃渲染前快照',
  branch: 'style/r26-b1-glass',
  createdAtMs: 1766150400000,
  treeSha: '9a4f2c8d1e7b',
);

const _sampleDiffMain = '''
diff --git a/app/lib/ui/detail/checkpoint_diff_sheet.dart b/app/lib/ui/detail/checkpoint_diff_sheet.dart
index 1029ab3..74cc21e 100644
--- a/app/lib/ui/detail/checkpoint_diff_sheet.dart
+++ b/app/lib/ui/detail/checkpoint_diff_sheet.dart
@@ -952,10 +952,8 @@ class _CheckpointDiffSheetState
-  final side = BorderSide(color: t.sep, width: 0.5);
-  final shadows = [BoxShadow(blurRadius: 18)];
+  final ambientTier = resolveAmbientGlassTier(context);
+  final isSolid = ambientTier == GrassBagGlassTier.solid;
+  final side = highContrast
+      ? BorderSide(color: t.sepStrong, width: 1.0)
+      : BorderSide.none;
''';

const _sampleDiffSecondary = '''
diff --git a/app/lib/ui/detail/workspace_search_pane.dart b/app/lib/ui/detail/workspace_search_pane.dart
index 9ab120f..3fe882a 100644
--- a/app/lib/ui/detail/workspace_search_pane.dart
+++ b/app/lib/ui/detail/workspace_search_pane.dart
@@ -1468,6 +1468,5 @@ Widget _buildMatchRow
   decoration: BoxDecoration(
     color: highlightBg,
     borderRadius: BorderRadius.circular(4.5),
-    border: Border.all(color: highlightBorder, width: 0.5),
+    border: highContrast ? Border.all(color: t.primary) : null,
   ),
''';

WorkspaceCheckpointDiffResult _sampleDiffResult() =>
    const WorkspaceCheckpointDiffResult(
      checkpointId: 'ckpt-r26-b1-001',
      files: [
        WorkspaceCheckpointDiffFile(
          path: 'app/lib/ui/detail/checkpoint_diff_sheet.dart',
          status: 'modified',
          additions: 5,
          deletions: 2,
          diff: _sampleDiffMain,
        ),
        WorkspaceCheckpointDiffFile(
          path: 'app/lib/ui/detail/workspace_search_pane.dart',
          status: 'modified',
          additions: 1,
          deletions: 1,
          diff: _sampleDiffSecondary,
        ),
      ],
      diff: '$_sampleDiffMain\n$_sampleDiffSecondary',
      totalAdditions: 6,
      totalDeletions: 3,
      checkpoint: {
        'id': 'ckpt-r26-b1-001',
        'label': '重构液态玻璃渲染前快照',
      },
    );

WorkspaceSearchResult _sampleSearchResult() => const WorkspaceSearchResult(
      ok: true,
      query: 'glassTier',
      engine: 'rg',
      matches: [
        WorkspaceSearchMatch(
          path: 'app/lib/ui/detail/checkpoint_diff_sheet.dart',
          line: 877,
          column: 18,
          text: 'final effectiveTier = resolveAmbientGlassTier(context);',
          submatches: [
            WorkspaceSearchSubmatch(match: 'GlassTier', start: 36, end: 45),
          ],
        ),
        WorkspaceSearchMatch(
          path: 'app/lib/ui/detail/checkpoint_diff_sheet.dart',
          line: 1142,
          column: 12,
          text: 'tier: glassTier, // adaptive liquid / frosted / solid',
          submatches: [
            WorkspaceSearchSubmatch(match: 'glassTier', start: 6, end: 15),
          ],
        ),
        WorkspaceSearchMatch(
          path: 'app/lib/ui/detail/workspace_search_pane.dart',
          line: 771,
          column: 11,
          text: 'tier: ambientTier, // unified glassTier scope',
          submatches: [
            WorkspaceSearchSubmatch(match: 'glassTier', start: 30, end: 39),
          ],
        ),
      ],
      totalMatches: 3,
      truncated: false,
      durationMs: 12,
    );

Capabilities _readyCaps() => Capabilities.fromJson({
      'v': 1,
      'bootId': 'boot-r26-b1',
      'capabilities': {
        'checkpointDiff': true,
        'checkpointPartialRestore': true,
        'workspaceSearch': true,
      },
      'domains': {
        'files': {
          'ok': true,
          'features': [
            'browse',
            'changes',
            'gitOps',
            'checkpoints',
            'checkpointDiff',
            'checkpointPartialRestore',
          ],
        },
        'search': {'ok': true},
        'workspace': {'ok': true},
      },
    });

GrassBagController _makeController({required GrassBagGlassTier tier}) {
  final ctrl = GrassBagController();
  const session = ChatSessionItem(
    id: 'sess-r26-b1',
    title: 'R26-B1 液态玻璃精修',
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
      (Platform.environment['GB_R26_CAPTURE_DIR'] ?? '').trim().isNotEmpty;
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
                    Color(0xFF0A0C10),
                    Color(0xFF101319),
                    Color(0xFF0B0D12),
                  ]
                : const [
                    Color(0xFFEEF3F9),
                    Color(0xFFF6F8FB),
                    Color(0xFFE7EFF7),
                  ],
          ),
        ),
      ),
      Positioned(
        top: -30,
        right: -20,
        child: Container(
          width: 210,
          height: 210,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [
                tokens.primary.withValues(
                  alpha: brightness == Brightness.dark ? 0.14 : 0.15,
                ),
                Colors.transparent,
              ],
            ),
          ),
        ),
      ),
      Positioned(
        bottom: 60,
        left: -30,
        child: Container(
          width: 220,
          height: 220,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [
                tokens.ok.withValues(
                  alpha: brightness == Brightness.dark ? 0.09 : 0.10,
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
          child: GrassBagGlobalToastHost(
            child: inner ?? const SizedBox.shrink(),
          ),
        ),
      ),
    ),
    home: Scaffold(
      backgroundColor: brightness == Brightness.dark
          ? const Color(0xFF0A0C10)
          : const Color(0xFFF2F5FA),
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

Future<void> _maybeCapture(
  WidgetTester tester,
  GlobalKey key,
  String filename,
) async {
  final dir = Platform.environment['GB_R26_CAPTURE_DIR']?.trim() ?? '';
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

ShapeDecoration _findShapeDecorationForKey(WidgetTester tester, Key key) {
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
  expect(desc, findsWidgets, reason: 'No ShapeDecoration inside $key');
  final w = tester.widget(desc.first);
  return (w is DecoratedBox
      ? w.decoration
      : (w as Container).decoration!) as ShapeDecoration;
}

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    GrassBagStorage.instance.resetCacheForTest();
    if ((Platform.environment['GB_R26_CAPTURE_DIR'] ?? '').trim().isNotEmpty) {
      await _loadRealFontsIfAvailable();
    }
  });

  group('R26-B1 CheckpointDiffSheet liquid glass & tiers', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      for (final tier in GrassBagGlassTier.values) {
        testWidgets(
          'adapts surface, close button, pills, footer, and diff well ($mode/${tier.name})',
          (tester) async {
            tester.view.physicalSize = const Size(420, 880);
            tester.view.devicePixelRatio = 1.0;
            addTearDown(tester.view.reset);

            final ctrl = _makeController(tier: tier);
            final container = ProviderContainer(
              overrides: [appProvider.overrideWith((_) => ctrl)],
            );
            final tokens =
                GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
            var closed = false;

            await tester.pumpWidget(
              _wrapHarness(
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: CheckpointDiffSheet(
                    checkpoint: _sampleCheckpoint,
                    initialDiff: _sampleDiffResult(),
                    showDragHandle: true,
                    onClose: (_) => closed = true,
                  ),
                ),
                container: container,
                brightness: brightness,
                tier: tier,
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));

            // 1. Sheet shell surface adapts cleanly with zero hand-written hard border/shadow.
            final surface = tester.widget(
              find.byKey(const ValueKey('checkpoint-diff-sheet-surface')),
            );
            if (tier == GrassBagGlassTier.solid) {
              expect(surface, isA<DecoratedBox>());
              final dec = (surface as DecoratedBox).decoration as ShapeDecoration;
              expect(dec.color, equals(tokens.cardSolid));
              expect(
                (dec.shape as RoundedSuperellipseBorder).side,
                BorderSide.none,
              );
              expect(dec.shadows, isNull);
            } else {
              expect(surface, isA<GrassBagGlass>());
              expect((surface as GrassBagGlass).tier, equals(tier));
            }

            // 2. Close button reuses GrassBagGlassCircleButton.
            final closeBtn = find.byKey(const ValueKey('ckpt-close-btn'));
            expect(closeBtn, findsOneWidget);
            expect(tester.widget(closeBtn), isA<GrassBagGlassCircleButton>());
            expect(
              (tester.widget(closeBtn) as GrassBagGlassCircleButton).tier,
              equals(tier),
            );

            // 3. Action pills are borderless StadiumBorder tonal capsules.
            for (final pillKey in const [
              ValueKey('ckpt-select-all-btn'),
              ValueKey('ckpt-invert-select-btn'),
            ]) {
              final pillDec = _findShapeDecorationForKey(tester, pillKey);
              expect(pillDec.shape, isA<StadiumBorder>());
              expect((pillDec.shape as StadiumBorder).side, BorderSide.none);
            }

            // 4. Unified diff well uses borderless tonal well in non-high-contrast mode.
            final wellDec = _findShapeDecorationForKey(
              tester,
              const ValueKey('ckpt-diff-well-surface'),
            );
            expect(wellDec.shape, isA<RoundedSuperellipseBorder>());
            expect(
              (wellDec.shape as RoundedSuperellipseBorder).side,
              BorderSide.none,
            );

            // 5. Footer bar omits hard top border in non-high-contrast mode.
            final footerContainer = tester
                .widgetList<Container>(
                  find.ancestor(
                    of: find.byKey(const ValueKey('ckpt-confirm-rollback-btn')),
                    matching: find.byType(Container),
                  ),
                )
                .where((c) => c.decoration is BoxDecoration)
                .first;
            expect(
              (footerContainer.decoration! as BoxDecoration).border,
              isNull,
            );

            // Verify close interaction still fires callback.
            await tester.tap(closeBtn);
            await tester.pump();
            expect(closed, isTrue);
            expect(tester.takeException(), isNull);

            await tester.pumpWidget(const SizedBox.shrink());
            container.dispose();
            await tester.pump(const Duration(seconds: 1));
          },
        );
      }
    }

    testWidgets(
      'restores accessible high-contrast borders on shell, pills, footer, and diff well',
      (tester) async {
        tester.view.physicalSize = const Size(420, 880);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final ctrl = _makeController(tier: GrassBagGlassTier.liquid);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        final tokens =
            GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);

        await tester.pumpWidget(
          _wrapHarness(
            Padding(
              padding: const EdgeInsets.all(12),
              child: CheckpointDiffSheet(
                checkpoint: _sampleCheckpoint,
                initialDiff: _sampleDiffResult(),
                showDragHandle: true,
                onClose: (_) {},
              ),
            ),
            container: container,
            brightness: Brightness.light,
            tier: GrassBagGlassTier.liquid,
            highContrast: true,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        final shell = tester.widget<DecoratedBox>(
          find.byKey(const ValueKey('checkpoint-diff-sheet-surface')),
        );
        final shellShape =
            (shell.decoration as ShapeDecoration).shape as RoundedSuperellipseBorder;
        expect(shellShape.side.width, closeTo(1.0, 0.01));
        expect(shellShape.side.color, tokens.sepStrong);

        final pillShape = _findShapeDecorationForKey(
          tester,
          const ValueKey('ckpt-select-all-btn'),
        ).shape as StadiumBorder;
        expect(pillShape.side.width, closeTo(0.9, 0.01));
        expect(pillShape.side.color, tokens.sepStrong);

        final wellShape = _findShapeDecorationForKey(
          tester,
          const ValueKey('ckpt-diff-well-surface'),
        ).shape as RoundedSuperellipseBorder;
        expect(wellShape.side.width, closeTo(1.0, 0.01));
        expect(wellShape.side.color, tokens.sepStrong);

        final footerContainer = tester
            .widgetList<Container>(
              find.ancestor(
                of: find.byKey(const ValueKey('ckpt-confirm-rollback-btn')),
                matching: find.byType(Container),
              ),
            )
            .where((c) => c.decoration is BoxDecoration)
            .first;
        final footerBorder =
            (footerContainer.decoration! as BoxDecoration).border as Border;
        expect(footerBorder.top.width, closeTo(1.0, 0.01));
        expect(footerBorder.top.color, tokens.sepStrong);

        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(seconds: 1));
      },
    );
  });

  group('R26-B1 WorkspaceSearchPane liquid glass & tiers', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      for (final tier in GrassBagGlassTier.values) {
        testWidgets(
          'removes hard match highlight borders and adapts dividers ($mode/${tier.name})',
          (tester) async {
            tester.view.physicalSize = const Size(420, 880);
            tester.view.devicePixelRatio = 1.0;
            addTearDown(tester.view.reset);

            final ctrl = _makeController(tier: tier);
            final container = ProviderContainer(
              overrides: [appProvider.overrideWith((_) => ctrl)],
            );

            await tester.pumpWidget(
              _wrapHarness(
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: WorkspaceSearchPane(
                    initialQuery: 'glassTier',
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
                ),
                container: container,
                brightness: brightness,
                tier: tier,
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));

            // 1. Keycaps adapt across solid vs liquid/frosted.
            final caseKeycap = find.byKey(
              const ValueKey('workspace-search-toggle-case'),
            );
            expect(caseKeycap, findsOneWidget);
            final keycapFresnel = find.descendant(
              of: caseKeycap,
              matching: find.byType(GrassBagFresnelGlassSurface),
            );
            if (tier == GrassBagGlassTier.solid) {
              expect(keycapFresnel, findsNothing);
            } else {
              expect(keycapFresnel, findsOneWidget);
            }

            // 2. No hard 4-sided Border.all on keyword highlight spans or match rows.
            final paneRoot = find.byKey(const ValueKey('workspace-search-pane'));
            for (final containerWidget in tester.widgetList<Container>(
              find.descendant(of: paneRoot, matching: find.byType(Container)),
            )) {
              final dec = containerWidget.decoration;
              if (dec is BoxDecoration && dec.border is Border) {
                final b = dec.border! as Border;
                final isFourSided = b.top.width > 0 &&
                    b.right.width > 0 &&
                    b.bottom.width > 0 &&
                    b.left.width > 0;
                expect(
                  isFourSided,
                  isFalse,
                  reason: 'Unexpected hard 4-sided border in $mode/${tier.name}',
                );
              }
            }

            // 3. Gutter right rule converges cleanly in liquid tier and returns in frosted/solid.
            final gutterBox = tester
                .widgetList<Container>(
                  find.ancestor(
                    of: find.byKey(const ValueKey('search-gutter-line-877')),
                    matching: find.byType(Container),
                  ),
                )
                .firstWhere((c) => c.decoration is BoxDecoration);
            final gutterBorder =
                (gutterBox.decoration! as BoxDecoration).border;
            if (tier == GrassBagGlassTier.liquid) {
              expect(gutterBorder, isNull);
            } else {
              expect(gutterBorder, isA<Border>());
              expect((gutterBorder! as Border).right.width, closeTo(0.5, 0.01));
            }

            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox.shrink());
            container.dispose();
            await tester.pump(const Duration(seconds: 1));
          },
        );
      }
    }

    testWidgets(
      'restores accessible high-contrast borders on highlights, keycaps, and gutter rule',
      (tester) async {
        tester.view.physicalSize = const Size(420, 880);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final ctrl = _makeController(tier: GrassBagGlassTier.liquid);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        final tokens =
            GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);

        await tester.pumpWidget(
          _wrapHarness(
            Padding(
              padding: const EdgeInsets.all(12),
              child: WorkspaceSearchPane(
                initialQuery: 'glassTier',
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
            ),
            container: container,
            brightness: Brightness.light,
            tier: GrassBagGlassTier.liquid,
            highContrast: true,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        final globShape = _findShapeDecorationForKey(
          tester,
          const ValueKey('workspace-search-glob-field'),
        ).shape as RoundedSuperellipseBorder;
        expect(globShape.side.width, closeTo(1.0, 0.01));
        expect(globShape.side.color, tokens.sepStrong);

        final gutterBox = tester
            .widgetList<Container>(
              find.ancestor(
                of: find.byKey(const ValueKey('search-gutter-line-877')),
                matching: find.byType(Container),
              ),
            )
            .firstWhere((c) => c.decoration is BoxDecoration);
        final gutterBorder =
            (gutterBox.decoration! as BoxDecoration).border as Border;
        expect(gutterBorder.right.width, closeTo(1.0, 0.01));
        expect(gutterBorder.right.color, tokens.sepStrong);

        final paneRoot = find.byKey(const ValueKey('workspace-search-pane'));
        final hasHighlightBorder = tester
            .widgetList<Container>(
              find.descendant(of: paneRoot, matching: find.byType(Container)),
            )
            .any((c) {
          final dec = c.decoration;
          if (dec is BoxDecoration && dec.border is Border) {
            final b = dec.border! as Border;
            return b.top.width == 1.0 &&
                b.right.width == 1.0 &&
                b.bottom.width == 1.0 &&
                b.left.width == 1.0 &&
                b.top.color == tokens.primary;
          }
          return false;
        });
        expect(hasHighlightBorder, isTrue);

        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(seconds: 1));
      },
    );
  });

  testWidgets('capture R26-B1 before/after composite panels', (tester) async {
    final dir = Platform.environment['GB_R26_CAPTURE_DIR']?.trim() ?? '';
    final phase = Platform.environment['GB_R26_PHASE']?.trim() ?? 'after';
    if (dir.isEmpty) return;

    tester.view.physicalSize = const Size(420, 1080);
    tester.view.devicePixelRatio = 1.0;
    tester.view.viewPadding = const FakeViewPadding(top: 18, bottom: 16);
    tester.view.padding = const FakeViewPadding(top: 18, bottom: 16);
    addTearDown(tester.view.reset);

    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';
      for (final tier in [GrassBagGlassTier.liquid, GrassBagGlassTier.solid]) {
        final ctrl = _makeController(tier: tier);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        final key = GlobalKey();
        final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);
        final tierTitle = tier == GrassBagGlassTier.liquid
            ? 'Liquid 液态玻璃'
            : 'Solid 实体降级';

        await tester.pumpWidget(
          _wrapHarness(
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
              child: SingleChildScrollView(
                physics: const NeverScrollableScrollPhysics(),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(left: 4, bottom: 6),
                      child: Text(
                        phase == 'before'
                            ? '改前 (origin/main) · $tierTitle'
                            : '改后 (iOS 27 精修) · $tierTitle',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                          color: t.text,
                        ),
                      ),
                    ),
                    CheckpointDiffSheet(
                      checkpoint: _sampleCheckpoint,
                      initialDiff: _sampleDiffResult(),
                      showDragHandle: true,
                      onClose: (_) {},
                    ),
                    const SizedBox(height: 14),
                    Padding(
                      padding: const EdgeInsets.only(left: 4, bottom: 6),
                      child: Text(
                        '工作区全文搜索面板 · $tierTitle',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w700,
                          color: t.text2,
                        ),
                      ),
                    ),
                    WorkspaceSearchPane(
                      initialQuery: 'glassTier',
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
            brightness: brightness,
            tier: tier,
            boundaryKey: key,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await _maybeCapture(tester, key, '${phase}_${mode}_${tier.name}.png');
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(seconds: 1));
      }
    }
  });
}
