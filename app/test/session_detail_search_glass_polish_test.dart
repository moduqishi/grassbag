import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/detail/session_detail_page.dart';
import 'package:grassbag/ui/detail/workspace_search_pane.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _sampleDiff = '''@@ -1301,8 +1301,7 @@ Widget build(BuildContext context) {
     return GrassBagFresnelGlassSurface(
       borderRadius: 18,
-      paintTopSheen: true,
+      paintTopSheen: false,
+      clipBehavior: Clip.antiAlias,
       padding: EdgeInsets.zero,
-      child: ClipRRect(
-        child: Column(
+      child: Column(
''';

const _sampleSearchResult = WorkspaceSearchResult(
  ok: true,
  query: 'Fresnel',
  engine: 'rg',
  truncated: false,
  durationMs: 11,
  totalMatches: 2,
  matches: [
    WorkspaceSearchMatch(
      path: 'app/lib/ui/detail/workspace_search_pane.dart',
      line: 1301,
      column: 12,
      text: '    return GrassBagFresnelGlassSurface(',
      submatches: [WorkspaceSearchSubmatch(start: 19, end: 26, match: 'Fresnel')],
    ),
    WorkspaceSearchMatch(
      path: 'app/lib/ui/detail/session_detail_page.dart',
      line: 5739,
      column: 16,
      text: '        child: GrassBagFresnelGlassSurface(',
      submatches: [WorkspaceSearchSubmatch(start: 23, end: 30, match: 'Fresnel')],
    ),
  ],
);

void _seedState(GrassBagController ctrl, {required GrassBagGlassTier tier}) {
  const session = ChatSessionItem(
    id: 'sess-r18-b1',
    title: 'iOS 27 液态玻璃回归校验',
    group: '今天',
    cwd: '/Users/dev/grassbag',
  );
  ctrl.state = ctrl.state.copyWith(
    connectionPhase: ConnectionPhase.connected,
    glassTier: tier,
    sessions: [session],
    activeSessionId: session.id,
    activeWorkspace: '/Users/dev/grassbag',
    modelShort: 'Gemini Pro',
    contextPct: 42,
    contextUsedK: 84,
    contextMaxK: 200,
    workspaceCurrentPath: 'app/lib/ui/detail',
    workspaceFiles: const [
      WorkspaceFileNode(
        name: 'session_detail_page.dart',
        path: 'app/lib/ui/detail/session_detail_page.dart',
        isDir: false,
        subtitle: '284 KB · Dart',
      ),
    ],
    workspaceDiffs: const [
      WorkspaceDiffRecord(
        path: 'app/lib/ui/detail/workspace_search_pane.dart',
        summary: '已修改',
        added: 2,
        removed: 3,
        unifiedDiff: _sampleDiff,
      ),
    ],
    sessionTelemetry: const SessionTelemetry(
      stepsCount: 9,
      uncachedInputTokens: 9000,
      outputTokens: 4200,
      cacheReadTokens: 32000,
      lastModel: 'gemini-3.0-pro',
      ttftMs: 380,
      ttftSteps: 1,
      decodeMs: 60000,
      decodeTokens: 4200,
      systemTokens: 10000,
      toolsTokens: 14000,
      messageTokens: 60000,
      pressureTokens: 84000,
      contextWindow: 200000,
    ),
  );
}

ThemeData _theme(Brightness brightness) =>
    GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('R18-B1 static liquid glass contracts', () {
    test('zero paintTopSheen: true literals and zero 0.6/0.7px borders remain', () {
      final detailSrc = File('lib/ui/detail/session_detail_page.dart').readAsStringSync();
      final searchSrc = File('lib/ui/detail/workspace_search_pane.dart').readAsStringSync();

      expect(
        RegExp(r'paintTopSheen\s*:\s*true').hasMatch(detailSrc),
        isFalse,
        reason: 'Layer-1 cards/pills in session_detail_page.dart must disable paintTopSheen',
      );
      expect(
        RegExp(r'paintTopSheen\s*:\s*true').hasMatch(searchSrc),
        isFalse,
        reason: 'Search result group cards in workspace_search_pane.dart must disable paintTopSheen',
      );
      expect(
        RegExp(r'Border(?:\.all|Side)\([^)]*width:\s*0\.[67]\b').hasMatch(detailSrc),
        isFalse,
        reason: '0.6/0.7px hairline borders in session_detail_page.dart must converge to 0.5px',
      );
    });
  });

  group('R18-B1 widget visual contracts across tiers & brightness', () {
    for (final tier in GrassBagGlassTier.values) {
      for (final brightness in [Brightness.light, Brightness.dark]) {
        testWidgets(
          'detail tablet pane & telemetry badges satisfy contracts (${tier.name}, ${brightness.name})',
          (tester) async {
            tester.view.devicePixelRatio = 2.0;
            tester.view.physicalSize = const Size(880, 1800);
            addTearDown(() {
              tester.view.resetPhysicalSize();
              tester.view.resetDevicePixelRatio();
            });

            final container = ProviderContainer();
            addTearDown(container.dispose);
            _seedState(container.read(appProvider.notifier), tier: tier);
            final t = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

            // 1. Timeline tab (expanded telemetry card) inside tablet pane
            await tester.pumpWidget(
              UncontrolledProviderScope(
                container: container,
                child: MaterialApp(
                  theme: _theme(brightness),
                  home: Scaffold(
                    body: SessionDetailContent(
                      isTabletPane: true,
                      paneWidth: 440,
                      initialTab: 4,
                      onOpenTerminal: () {},
                      onOpenWebUi: () {},
                      onOpenHostDetail: (_) {},
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();

            expect(tester.takeException(), isNull);

            // Tablet pane root uses flat t.sidebarDocked (no LinearGradient) with 0.5px left border
            final paneContainers = tester.widgetList<Container>(find.byType(Container));
            final tabletInspector = paneContainers.firstWhere(
              (c) =>
                  c.constraints?.maxWidth == 440 &&
                  c.decoration is BoxDecoration &&
                  (c.decoration! as BoxDecoration).border is Border,
            );
            final paneDec = tabletInspector.decoration! as BoxDecoration;
            expect(paneDec.gradient, isNull);
            expect(paneDec.color, t.sidebarDocked);
            final leftBorder = (paneDec.border! as Border).left;
            expect(leftBorder.width, 0.5);

            // Expanded model badge is frameless tonal StadiumBorder pill, NOT nested Fresnel surface
            final expandedBadgeFinder = find.byKey(const ValueKey('telemetry-model-badge-expanded'));
            expect(expandedBadgeFinder, findsOneWidget);
            final expandedBadge = tester.widget<DecoratedBox>(expandedBadgeFinder);
            final expandedDec = expandedBadge.decoration as ShapeDecoration;
            expect(expandedDec.color, t.primarySoft);
            expect(expandedDec.shape, isA<StadiumBorder>());
            expect((expandedDec.shape as StadiumBorder).side, BorderSide.none);
            expect(
              find.descendant(
                of: expandedBadgeFinder,
                matching: find.byType(GrassBagFresnelGlassSurface),
              ),
              findsNothing,
            );

            // 2. Diffs tab (compact telemetry card + diff hunk capsule)
            await tester.pumpWidget(
              UncontrolledProviderScope(
                container: container,
                child: MaterialApp(
                  theme: _theme(brightness),
                  home: Scaffold(
                    body: SessionDetailContent(
                      key: ValueKey('diffs-${tier.name}-${brightness.name}'),
                      isTabletPane: true,
                      paneWidth: 440,
                      initialTab: 1,
                      onOpenTerminal: () {},
                      onOpenWebUi: () {},
                      onOpenHostDetail: (_) {},
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();

            expect(tester.takeException(), isNull);

            final compactBadgeFinder = find.byKey(const ValueKey('telemetry-model-badge-compact'));
            expect(compactBadgeFinder, findsOneWidget);
            final compactBadge = tester.widget<DecoratedBox>(compactBadgeFinder);
            final compactDec = compactBadge.decoration as ShapeDecoration;
            expect(compactDec.color, t.primarySoft);
            expect(compactDec.shape, isA<StadiumBorder>());
            expect((compactDec.shape as StadiumBorder).side, BorderSide.none);
            expect(
              find.descendant(
                of: compactBadgeFinder,
                matching: find.byType(GrassBagFresnelGlassSurface),
              ),
              findsNothing,
            );

            final hunkCapsuleFinder = find.byKey(const ValueKey('diff-hunk-capsule-0'));
            expect(hunkCapsuleFinder, findsOneWidget);
            expect(
              tester.widget<GrassBagFresnelGlassSurface>(hunkCapsuleFinder).paintTopSheen,
              isFalse,
            );

            // Every GrassBagFresnelGlassSurface on the Diffs pane except the active breadcrumb pill
            // must have paintTopSheen == false.
            final allSurfaces = tester.widgetList<GrassBagFresnelGlassSurface>(
              find.byType(GrassBagFresnelGlassSurface),
            );
            expect(allSurfaces, isNotEmpty);
            for (final surface in allSurfaces) {
              expect(surface.paintTopSheen, isFalse);
            }
          },
        );
      }
    }

    for (final tier in GrassBagGlassTier.values) {
      testWidgets(
        'workspace search group cards use direct Clip.antiAlias superellipse & paintTopSheen: false (${tier.name})',
        (tester) async {
          final container = ProviderContainer();
          addTearDown(container.dispose);
          _seedState(container.read(appProvider.notifier), tier: tier);

          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: MaterialApp(
                theme: _theme(Brightness.dark),
                home: Scaffold(
                  body: Padding(
                    padding: const EdgeInsets.all(16),
                    child: WorkspaceSearchPane(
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
                          _sampleSearchResult,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.enterText(find.byType(CupertinoTextField).first, 'Fresnel');
          await tester.pump(const Duration(milliseconds: 450));
          await tester.pump(const Duration(milliseconds: 200));

          expect(tester.takeException(), isNull);

          final groupFinder = find.byKey(
            const ValueKey('workspace-search-group-app/lib/ui/detail/workspace_search_pane.dart'),
          );
          expect(groupFinder, findsOneWidget);

          final groupSurface = tester.widget<GrassBagFresnelGlassSurface>(groupFinder);
          expect(groupSurface.paintTopSheen, isFalse);
          expect(groupSurface.clipBehavior, Clip.antiAlias);

          // Redundant ClipRRect directly wrapping the group's Column must be gone.
          expect(
            find.descendant(
              of: groupFinder,
              matching: find.byType(ClipRRect),
            ),
            findsNothing,
          );
          expect(
            find.descendant(
              of: groupFinder,
              matching: find.byType(ClipRSuperellipse),
            ),
            findsAtLeastNWidgets(1),
          );
        },
      );
    }
  });
}
