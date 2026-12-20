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
  id: 'ckpt-r38-b1-001',
  label: '精修中性液态玻璃前快照',
  branch: 'style/r38-b1-checkpoint-diff-sheet-glass',
  createdAtMs: 1766150400000,
  treeSha: 'c48e91d0f2ab',
);

const _sampleDiffMain = '''
diff --git a/app/lib/ui/detail/checkpoint_diff_sheet.dart b/app/lib/ui/detail/checkpoint_diff_sheet.dart
index 1029ab3..74cc21e 100644
--- a/app/lib/ui/detail/checkpoint_diff_sheet.dart
+++ b/app/lib/ui/detail/checkpoint_diff_sheet.dart
@@ -900,10 +900,11 @@ class _CheckpointDiffSheetState
-  final sheetTint = t.isDark
-      ? const Color(0xFF14171F).withValues(alpha: 0.80)
-      : Colors.white.withValues(alpha: 0.76);
+  final useSolidSurface = isSolid || highContrast || reduceTransparency;
+  final sheetTint = t.isDark
+      ? const Color(0xFF161616).withValues(alpha: 0.78)
+      : Colors.white.withValues(alpha: 0.76);
   final hairlineColor = highContrast
       ? t.sepStrong
       : Colors.black.withValues(alpha: 0.055);
''';

const _sampleDiffSecondary = '''
diff --git a/app/lib/ui/detail/file_preview.dart b/app/lib/ui/detail/file_preview.dart
index 9ab120f..3fe882a 100644
--- a/app/lib/ui/detail/file_preview.dart
+++ b/app/lib/ui/detail/file_preview.dart
@@ -120,4 +120,4 @@ Widget _buildWell
-  color: const Color(0xFF0E1117),
+  color: const Color(0xFF111111),
''';

WorkspaceCheckpointDiffResult _sampleDiffResult({
  bool includeBinary = false,
  bool onlyEmpty = false,
}) {
  if (onlyEmpty) {
    return const WorkspaceCheckpointDiffResult(
      checkpointId: 'ckpt-r38-b1-001',
      files: [
        WorkspaceCheckpointDiffFile(
          path: 'app/assets/empty_marker.txt',
          status: 'modified',
          additions: 0,
          deletions: 0,
          diff: '',
        ),
      ],
      diff: '',
      totalAdditions: 0,
      totalDeletions: 0,
      checkpoint: {
        'id': 'ckpt-r38-b1-001',
        'label': '精修中性液态玻璃前快照',
      },
    );
  }
  return WorkspaceCheckpointDiffResult(
    checkpointId: 'ckpt-r38-b1-001',
    files: [
      const WorkspaceCheckpointDiffFile(
        path: 'app/lib/ui/detail/checkpoint_diff_sheet.dart',
        status: 'modified',
        additions: 4,
        deletions: 3,
        diff: _sampleDiffMain,
      ),
      if (includeBinary)
        const WorkspaceCheckpointDiffFile(
          path: 'app/assets/preview_icon.png',
          status: 'modified',
          additions: 0,
          deletions: 0,
          binary: true,
          diff: '',
        )
      else
        const WorkspaceCheckpointDiffFile(
          path: 'app/lib/ui/detail/file_preview.dart',
          status: 'added',
          additions: 1,
          deletions: 1,
          diff: _sampleDiffSecondary,
        ),
    ],
    diff: '$_sampleDiffMain\n$_sampleDiffSecondary',
    totalAdditions: 5,
    totalDeletions: 4,
    checkpoint: const {
      'id': 'ckpt-r38-b1-001',
      'label': '精修中性液态玻璃前快照',
    },
  );
}

Capabilities _readyCaps() => Capabilities.fromJson({
      'v': 1,
      'bootId': 'boot-r38-b1',
      'capabilities': {
        'checkpointDiff': true,
        'checkpointPartialRestore': true,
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
        'workspace': {'ok': true},
      },
    });

GrassBagController _makeController({required GrassBagGlassTier tier}) {
  final ctrl = GrassBagController();
  const session = ChatSessionItem(
    id: 'sess-r38-b1',
    title: 'R38-B1 中性液态玻璃精修',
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
  bool disableAnimations = true,
  GlobalKey? boundaryKey,
}) {
  final captureRealFonts =
      (Platform.environment['GB_R38_CAPTURE_DIR'] ?? '').trim().isNotEmpty;
  final tokens = GrassBagTokens.resolve(
    GrassBagAccent.teal,
    brightness,
    highContrast: highContrast,
  );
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
                    Color(0xFF0E0E10),
                    Color(0xFF1A1A1C),
                    Color(0xFF111113),
                  ]
                : const [
                    Color(0xFFF3F3F5),
                    Color(0xFFFFFFFF),
                    Color(0xFFEDEDEF),
                  ],
          ),
        ),
      ),
      Positioned(
        top: 10,
        right: -24,
        child: Container(
          width: 220,
          height: 220,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [
                tokens.primary.withValues(
                  alpha: brightness == Brightness.dark ? 0.22 : 0.16,
                ),
                Colors.transparent,
              ],
            ),
          ),
        ),
      ),
      Positioned(
        bottom: 40,
        left: -30,
        child: Container(
          width: 240,
          height: 240,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(
              colors: [
                tokens.ok.withValues(
                  alpha: brightness == Brightness.dark ? 0.14 : 0.12,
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
        disableAnimations: disableAnimations,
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
          ? const Color(0xFF0E0E10)
          : const Color(0xFFF3F3F5),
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
  final dir = Platform.environment['GB_R38_CAPTURE_DIR']?.trim() ?? '';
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
    if ((Platform.environment['GB_R38_CAPTURE_DIR'] ?? '').trim().isNotEmpty) {
      await _loadRealFontsIfAvailable();
    }
  });

  group('R38-B1 CheckpointDiffSheet neutral surfaces & accessibility tiers', () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = brightness == Brightness.dark ? 'dark' : 'light';

      for (final tier in GrassBagGlassTier.values) {
        testWidgets(
          'renders neutral chrome and unified solid surface for $mode/${tier.name}',
          (tester) async {
            tester.view.physicalSize = const Size(420, 920);
            tester.view.devicePixelRatio = 1.0;
            addTearDown(tester.view.reset);

            final ctrl = _makeController(tier: tier);
            final container = ProviderContainer(
              overrides: [appProvider.overrideWith((_) => ctrl)],
            );
            final tokens = GrassBagTokens.resolve(
              GrassBagAccent.teal,
              brightness,
            );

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
                brightness: brightness,
                tier: tier,
              ),
            );
            await tester.pump();
            await tester.pump(const Duration(milliseconds: 250));

            // 1. Sheet shell surface.
            final shell = tester.widget(
              find.byKey(const ValueKey('checkpoint-diff-sheet-surface')),
            );
            if (tier == GrassBagGlassTier.solid) {
              expect(shell, isA<DecoratedBox>());
              final dec = (shell as DecoratedBox).decoration as ShapeDecoration;
              expect(dec.color, equals(tokens.cardSolid));
              expect(dec.color!.a, closeTo(1.0, 0.001));
              expect(
                (dec.shape as RoundedSuperellipseBorder).side,
                BorderSide.none,
              );
              expect(dec.shadows, isNull);
            } else {
              expect(shell, isA<GrassBagGlass>());
              final tint = (shell as GrassBagGlass).tintColor!;
              if (brightness == Brightness.dark) {
                // Pure neutral obsidian tint (zero cold blue bias).
                expect(tint.r, closeTo(tint.b, 0.01));
                expect(tint.g, closeTo(tint.b, 0.01));
              }
            }

            // 2. File checklist card.
            final checklistDec = _findShapeDecorationForKey(
              tester,
              const ValueKey('ckpt-file-checklist-card'),
            );
            if (tier == GrassBagGlassTier.solid) {
              expect(checklistDec.color!.a, closeTo(1.0, 0.001));
            }

            // 3. Diff well surface is opaque in solid and pure neutral in dark glass.
            final wellDec = _findShapeDecorationForKey(
              tester,
              const ValueKey('ckpt-diff-well-surface'),
            );
            expect(wellDec.color!.a,
                tier == GrassBagGlassTier.solid ? closeTo(1.0, 0.001) : lessThan(1.0));
            if (brightness == Brightness.dark &&
                tier != GrassBagGlassTier.solid) {
              expect(wellDec.color!.r, closeTo(wellDec.color!.b, 0.01));
              expect(wellDec.color!.g, closeTo(wellDec.color!.b, 0.01));
            }

            // 4. Footer bar is opaque in solid and neutral in dark glass.
            final footerContainer = tester
                .widgetList<Container>(
                  find.ancestor(
                    of: find.byKey(const ValueKey('ckpt-confirm-rollback-btn')),
                    matching: find.byType(Container),
                  ),
                )
                .where((c) => c.decoration is BoxDecoration)
                .first;
            final footerBg =
                (footerContainer.decoration! as BoxDecoration).color!;
            if (tier == GrassBagGlassTier.solid) {
              expect(footerBg.a, closeTo(1.0, 0.001));
            } else if (brightness == Brightness.dark) {
              expect(footerBg.r, closeTo(footerBg.b, 0.01));
              expect(footerBg.g, closeTo(footerBg.b, 0.01));
            }

            // 5. Checkbox unchecked border is neutral in light mode.
            await tester.tap(
              find.byKey(
                const ValueKey(
                  'ckpt-file-checkbox-app/lib/ui/detail/file_preview.dart',
                ),
              ),
            );
            await tester.pumpAndSettle();
            final uncheckedDec = _findShapeDecorationForKey(
              tester,
              const ValueKey(
                'ckpt-file-checkbox-app/lib/ui/detail/file_preview.dart',
              ),
            );
            final cbSide = (uncheckedDec.shape as RoundedSuperellipseBorder).side;
            expect(cbSide.color.r, closeTo(cbSide.color.b, 0.01));
            expect(cbSide.color.g, closeTo(cbSide.color.b, 0.01));

            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox.shrink());
            container.dispose();
            await tester.pump(const Duration(seconds: 1));
          },
        );
      }

      testWidgets(
        'degrades all surfaces to opaque solid under reduceTransparency ($mode/liquid)',
        (tester) async {
          tester.view.physicalSize = const Size(420, 920);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final ctrl = _makeController(tier: GrassBagGlassTier.liquid);
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          final tokens = GrassBagTokens.resolve(
            GrassBagAccent.teal,
            brightness,
          );

          await tester.pumpWidget(
            _wrapHarness(
              Padding(
                padding: const EdgeInsets.all(12),
                child: CheckpointDiffSheet(
                  checkpoint: _sampleCheckpoint,
                  initialDiff: _sampleDiffResult(includeBinary: true),
                  showDragHandle: true,
                  onClose: (_) {},
                ),
              ),
              container: container,
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              reduceTransparency: true,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          // Shell degrades to opaque DecoratedBox with t.cardSolid.
          final shell = tester.widget<DecoratedBox>(
            find.byKey(const ValueKey('checkpoint-diff-sheet-surface')),
          );
          final shellDec = shell.decoration as ShapeDecoration;
          expect(shellDec.color, equals(tokens.cardSolid));
          expect(shellDec.color!.a, closeTo(1.0, 0.001));
          expect(
            (shellDec.shape as RoundedSuperellipseBorder).side,
            BorderSide.none,
          );

          // Checklist card degrades to opaque solid (zero Fresnel glass).
          final checklistCard =
              find.byKey(const ValueKey('ckpt-file-checklist-card'));
          expect(
            find.descendant(
              of: checklistCard,
              matching: find.byType(GrassBagFresnelGlassSurface),
            ),
            findsNothing,
          );
          final checklistDec = _findShapeDecorationForKey(
            tester,
            const ValueKey('ckpt-file-checklist-card'),
          );
          expect(checklistDec.color!.a, closeTo(1.0, 0.001));

          // Diff well degrades to opaque solid.
          final wellDec = _findShapeDecorationForKey(
            tester,
            const ValueKey('ckpt-diff-well-surface'),
          );
          expect(wellDec.color!.a, closeTo(1.0, 0.001));

          // Hunk capsule suppresses Fresnel sheen under reduceTransparency.
          expect(
            find.descendant(
              of: find.byKey(const ValueKey('ckpt-diff-well-surface')),
              matching: find.byType(GrassBagFresnelGlassSurface),
            ),
            findsNothing,
          );

          // Footer degrades to opaque solid.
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
            (footerContainer.decoration! as BoxDecoration).color!.a,
            closeTo(1.0, 0.001),
          );

          // Tap binary file row to verify binary card also degrades to opaque solid.
          await tester.tap(
            find.byKey(
              const ValueKey('ckpt-file-row-app/assets/preview_icon.png'),
            ),
          );
          await tester.pumpAndSettle();
          final binaryCard =
              find.byKey(const ValueKey('ckpt-diff-binary-card'));
          expect(binaryCard, findsOneWidget);
          expect(
            find.descendant(
              of: binaryCard,
              matching: find.byType(GrassBagFresnelGlassSurface),
            ),
            findsNothing,
          );
          final binaryDec = _findShapeDecorationForKey(
            tester,
            const ValueKey('ckpt-diff-binary-card'),
          );
          expect(binaryDec.color!.a, closeTo(1.0, 0.001));

          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(seconds: 1));
        },
      );

      testWidgets(
        'enforces opaque surfaces and 1.0px sepStrong borders under highContrast ($mode/liquid)',
        (tester) async {
          tester.view.physicalSize = const Size(420, 920);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          final ctrl = _makeController(tier: GrassBagGlassTier.liquid);
          final container = ProviderContainer(
            overrides: [appProvider.overrideWith((_) => ctrl)],
          );
          final tokens = GrassBagTokens.resolve(
            GrassBagAccent.teal,
            brightness,
            highContrast: true,
          );

          await tester.pumpWidget(
            _wrapHarness(
              Padding(
                padding: const EdgeInsets.all(12),
                child: CheckpointDiffSheet(
                  checkpoint: _sampleCheckpoint,
                  initialDiff: _sampleDiffResult(includeBinary: true),
                  showDragHandle: true,
                  onClose: (_) {},
                ),
              ),
              container: container,
              brightness: brightness,
              tier: GrassBagGlassTier.liquid,
              highContrast: true,
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 250));

          final shellDec = tester
              .widget<DecoratedBox>(
                find.byKey(const ValueKey('checkpoint-diff-sheet-surface')),
              )
              .decoration as ShapeDecoration;
          expect(shellDec.color, equals(tokens.cardSolid));
          final shellSide =
              (shellDec.shape as RoundedSuperellipseBorder).side;
          expect(shellSide.width, closeTo(1.0, 0.01));
          expect(shellSide.color, equals(tokens.sepStrong));

          final checklistDec = _findShapeDecorationForKey(
            tester,
            const ValueKey('ckpt-file-checklist-card'),
          );
          expect(checklistDec.color!.a, closeTo(1.0, 0.001));
          final checklistSide =
              (checklistDec.shape as RoundedSuperellipseBorder).side;
          expect(checklistSide.width, closeTo(1.0, 0.01));
          expect(checklistSide.color, equals(tokens.sepStrong));

          final wellDec = _findShapeDecorationForKey(
            tester,
            const ValueKey('ckpt-diff-well-surface'),
          );
          expect(wellDec.color!.a, closeTo(1.0, 0.001));
          final wellSide = (wellDec.shape as RoundedSuperellipseBorder).side;
          expect(wellSide.width, closeTo(1.0, 0.01));
          expect(wellSide.color, equals(tokens.sepStrong));

          final footerContainer = tester
              .widgetList<Container>(
                find.ancestor(
                  of: find.byKey(const ValueKey('ckpt-confirm-rollback-btn')),
                  matching: find.byType(Container),
                ),
              )
              .where((c) => c.decoration is BoxDecoration)
              .first;
          final footerDec = footerContainer.decoration! as BoxDecoration;
          expect(footerDec.color!.a, closeTo(1.0, 0.001));
          final footerBorder = footerDec.border! as Border;
          expect(footerBorder.top.width, closeTo(1.0, 0.01));
          expect(footerBorder.top.color, equals(tokens.sepStrong));

          // Tap binary file row to verify 1.0px sepStrong border on binary card.
          await tester.tap(
            find.byKey(
              const ValueKey('ckpt-file-row-app/assets/preview_icon.png'),
            ),
          );
          await tester.pumpAndSettle();
          final binaryDec = _findShapeDecorationForKey(
            tester,
            const ValueKey('ckpt-diff-binary-card'),
          );
          expect(binaryDec.color!.a, closeTo(1.0, 0.001));
          final binarySide =
              (binaryDec.shape as RoundedSuperellipseBorder).side;
          expect(binarySide.width, closeTo(1.0, 0.01));
          expect(binarySide.color, equals(tokens.sepStrong));

          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          await tester.pump(const Duration(seconds: 1));
        },
      );
    }

    testWidgets(
      'empty diff card degrades to opaque solid with 1.0px sepStrong border in highContrast',
      (tester) async {
        tester.view.physicalSize = const Size(420, 920);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final ctrl = _makeController(tier: GrassBagGlassTier.liquid);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );
        final tokens = GrassBagTokens.resolve(
          GrassBagAccent.teal,
          Brightness.dark,
          highContrast: true,
        );

        await tester.pumpWidget(
          _wrapHarness(
            Padding(
              padding: const EdgeInsets.all(12),
              child: CheckpointDiffSheet(
                checkpoint: _sampleCheckpoint,
                initialDiff: _sampleDiffResult(onlyEmpty: true),
                showDragHandle: true,
                onClose: (_) {},
              ),
            ),
            container: container,
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.liquid,
            highContrast: true,
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        final emptyDec = _findShapeDecorationForKey(
          tester,
          const ValueKey('ckpt-diff-empty-card'),
        );
        expect(emptyDec.color!.a, closeTo(1.0, 0.001));
        final emptySide = (emptyDec.shape as RoundedSuperellipseBorder).side;
        expect(emptySide.width, closeTo(1.0, 0.01));
        expect(emptySide.color, equals(tokens.sepStrong));

        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(seconds: 1));
      },
    );

    testWidgets(
      'respects reduceMotion for checkbox animation and modal sheet transition',
      (tester) async {
        tester.view.physicalSize = const Size(420, 920);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final ctrl = _makeController(tier: GrassBagGlassTier.liquid);
        final container = ProviderContainer(
          overrides: [appProvider.overrideWith((_) => ctrl)],
        );

        await tester.pumpWidget(
          _wrapHarness(
            Builder(
              builder: (ctx) => Center(
                child: CupertinoButton(
                  key: const ValueKey('open-ckpt-sheet-btn'),
                  onPressed: () {
                    showCheckpointDiffSheet(
                      ctx,
                      checkpoint: _sampleCheckpoint,
                      initialDiff: _sampleDiffResult(),
                    );
                  },
                  child: const Text('打开'),
                ),
              ),
            ),
            container: container,
            brightness: Brightness.dark,
            tier: GrassBagGlassTier.liquid,
            disableAnimations: true,
          ),
        );
        await tester.pump();

        await tester.tap(find.byKey(const ValueKey('open-ckpt-sheet-btn')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 160));

        // Scrim uses pure neutral black alpha (zero cold blue-grey cast).
        final scrimBoxes = tester
            .widgetList<ColoredBox>(find.byType(ColoredBox))
            .where((b) => b.color.a > 0.30 && b.color.a < 0.55)
            .toList();
        expect(scrimBoxes, isNotEmpty);
        final scrim = scrimBoxes.first.color;
        expect(scrim.r, closeTo(0.0, 0.001));
        expect(scrim.g, closeTo(0.0, 0.001));
        expect(scrim.b, closeTo(0.0, 0.001));

        // Modal omits SlideTransition when reduceMotion is active.
        expect(find.byType(SlideTransition), findsNothing);

        // Checkbox AnimatedContainer uses Duration.zero when reduceMotion is active.
        final animatedBox = tester.widget<AnimatedContainer>(
          find.descendant(
            of: find.byKey(
              const ValueKey(
                'ckpt-file-checkbox-app/lib/ui/detail/checkpoint_diff_sheet.dart',
              ),
            ),
            matching: find.byType(AnimatedContainer),
          ),
        );
        expect(animatedBox.duration, equals(Duration.zero));

        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        container.dispose();
        await tester.pump(const Duration(seconds: 1));
      },
    );
  });

  testWidgets('capture R38-B1 before/after composite panels', (tester) async {
    final dir = Platform.environment['GB_R38_CAPTURE_DIR']?.trim() ?? '';
    final phase = Platform.environment['GB_R38_PHASE']?.trim() ?? 'after';
    if (dir.isEmpty) return;

    tester.view.physicalSize = const Size(420, 820);
    tester.view.devicePixelRatio = 1.0;
    tester.view.viewPadding = const FakeViewPadding(top: 16, bottom: 16);
    tester.view.padding = const FakeViewPadding(top: 16, bottom: 16);
    addTearDown(tester.view.reset);

    final scenarios = [
      (
        name: 'light_liquid',
        label: '亮色 · Liquid 液态玻璃',
        brightness: Brightness.light,
        tier: GrassBagGlassTier.liquid,
        highContrast: false,
        reduceTransparency: false,
      ),
      (
        name: 'dark_liquid',
        label: '暗色 · Liquid 液态玻璃',
        brightness: Brightness.dark,
        tier: GrassBagGlassTier.liquid,
        highContrast: false,
        reduceTransparency: false,
      ),
      (
        name: 'light_hc',
        label: '亮色 · 高对比度 (1px)',
        brightness: Brightness.light,
        tier: GrassBagGlassTier.liquid,
        highContrast: true,
        reduceTransparency: false,
      ),
      (
        name: 'dark_rt',
        label: '暗色 · 降低透明度 (Solid)',
        brightness: Brightness.dark,
        tier: GrassBagGlassTier.liquid,
        highContrast: false,
        reduceTransparency: true,
      ),
    ];

    for (final s in scenarios) {
      final ctrl = _makeController(tier: s.tier);
      final container = ProviderContainer(
        overrides: [appProvider.overrideWith((_) => ctrl)],
      );
      final key = GlobalKey();
      final t = GrassBagTokens.resolve(
        GrassBagAccent.teal,
        s.brightness,
        highContrast: s.highContrast,
      );
      final phaseTitle = phase == 'before' ? '改前 (origin/main)' : '改后 (R38-B1)';

      await tester.pumpWidget(
        _wrapHarness(
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
            child: SingleChildScrollView(
              physics: const NeverScrollableScrollPhysics(),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(left: 4, bottom: 8),
                    child: Text(
                      '$phaseTitle · ${s.label}',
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
