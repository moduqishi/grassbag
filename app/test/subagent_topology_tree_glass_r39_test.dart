import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/features/subagent_topology_tree.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart'
    show GlassAccessibilityScope;

enum _GlassMode {
  liquid,
  frosted,
  reduceTransparency,
  highContrast,
  solid,
}

List<SubagentItem> _fixtureItems() => const [
      SubagentItem(
        id: 'sub-run',
        name: '架构与协议分析员',
        role: 'Architecture',
        status: 'running',
        taskSummary: '验证液态玻璃三档无障碍材质与去冷蓝灰色阶',
        model: 'DeepSeek R1',
        durationLabel: '12.4s',
        worktreeBranch: 'style/r39-b2-glass',
        outputPreview: '[scan] 0 hardcoded cool blue-gray\n'
            '[apply] neutral semantic palette\n'
            '[verify] three-tier accessibility ok',
      ),
      SubagentItem(
        id: 'sub-done',
        name: '组件精修工匠',
        role: 'UI Engineer',
        status: 'completed',
        taskSummary: '清除分段切换器与静默标签冷蓝灰底色',
        model: 'Gemini Helium',
        durationLabel: '6.8s',
        outputPreview: '',
      ),
      SubagentItem(
        id: 'sub-wait',
        name: '回归验证器',
        role: 'QA',
        status: 'waiting',
        taskSummary: '等待材质渲染核验完成',
        model: 'DeepSeek V4',
        durationLabel: '1.9s',
        outputPreview: '',
      ),
    ];

Map<String, SessionBranchNode> _fixtureBranches() => const {
      'sub-run': SessionBranchNode(
        sessionId: 'sub-run',
        rootSessionId: 'sess-main',
        parentSessionId: 'sess-main',
      ),
      'sub-done': SessionBranchNode(
        sessionId: 'sub-done',
        rootSessionId: 'sess-main',
        parentSessionId: 'sub-run',
      ),
      'sub-wait': SessionBranchNode(
        sessionId: 'sub-wait',
        rootSessionId: 'sess-main',
        parentSessionId: 'sub-run',
      ),
    };

Widget _buildHarness({
  required Brightness brightness,
  required _GlassMode mode,
  bool supportsStreams = true,
}) {
  final tier = switch (mode) {
    _GlassMode.liquid => GrassBagGlassTier.liquid,
    _GlassMode.frosted => GrassBagGlassTier.frosted,
    _GlassMode.solid => GrassBagGlassTier.solid,
    // Deliberately keep scope at `liquid` so tests prove widget-level
    // `reduceTransparency` and `highContrast` independently downgrade surfaces.
    _GlassMode.reduceTransparency => GrassBagGlassTier.liquid,
    _GlassMode.highContrast => GrassBagGlassTier.liquid,
  };
  final reduceTransparency = mode == _GlassMode.reduceTransparency;
  final highContrast = mode == _GlassMode.highContrast;
  final items = _fixtureItems();
  final summary = SubagentTelemetrySummary.fromItems(items);
  final theme =
      GrassBagTokens.resolve(GrassBagAccent.teal, brightness).toMaterialTheme();

  return MaterialApp(
    theme: theme,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        disableAnimations: true,
        highContrast: highContrast,
      ),
      child: GrassBagGlassTierScope(
        tier: tier,
        child: GlassAccessibilityScope(
          reduceTransparency: reduceTransparency,
          reduceMotion: true,
          child: child ?? const SizedBox.shrink(),
        ),
      ),
    ),
    home: Scaffold(
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SubagentTelemetryBar(
              summary: summary,
              mode: SubagentViewMode.topology,
              onModeChanged: (_) {},
              supportsStreams: supportsStreams,
              kernelDisplayName: 'NovaCore',
            ),
            const SizedBox(height: 12),
            SubagentTopologyTree(
              items: items,
              supportsStreams: true,
              sessionBranches: _fixtureBranches(),
              rootSessionId: 'sess-main',
              rootAgentTitle: 'R39-B2 材质验证',
              rootAgentModel: 'Gemini Helium',
              onPrompt: (_) {},
              onInterrupt: (_) async {},
              onInspect: (_) {},
            ),
          ],
        ),
      ),
    ),
  );
}

void main() {
  test('source file contains zero hardcoded cool blue-gray colors', () {
    final source = File('lib/ui/features/subagent_topology_tree.dart')
        .readAsStringSync();
    expect(
      RegExp(r'122436|0E1E32', caseSensitive: false).hasMatch(source),
      isFalse,
      reason: 'Cool blue-gray hex literals must be completely removed.',
    );
    expect(
      RegExp(r'Color\(\s*0x').hasMatch(source),
      isFalse,
      reason: 'All surfaces should use neutral or GrassBagTokens semantic colors.',
    );
  });

  group('R39-B2 SubagentTopologyTree light/dark × accessibility glass matrix',
      () {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      for (final mode in _GlassMode.values) {
        final isSolidLike = mode == _GlassMode.solid ||
            mode == _GlassMode.reduceTransparency ||
            mode == _GlassMode.highContrast;
        final isHighContrast = mode == _GlassMode.highContrast;
        final isLightNormalGlass = brightness == Brightness.light &&
            (mode == _GlassMode.liquid || mode == _GlassMode.frosted);
        final label = '${brightness.name}/${mode.name}';
        final tokens = GrassBagTokens.resolve(GrassBagAccent.teal, brightness);

        testWidgets('renders surfaces, shadows, borders, and dividers ($label)',
            (tester) async {
          tester.view.physicalSize = const Size(412, 820);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.reset);

          await tester.pumpWidget(
            _buildHarness(
              brightness: brightness,
              mode: mode,
              supportsStreams: false,
            ),
          );
          await tester.pumpAndSettle();

          // 1. Segmented toggle track and selected pill.
          final topologyOption =
              find.byKey(const ValueKey('subagents-view-mode-topology'));
          expect(topologyOption, findsOneWidget);
          final selectedPill = tester.widget<AnimatedContainer>(
            find.descendant(
              of: topologyOption,
              matching: find.byType(AnimatedContainer),
            ),
          );
          final selectedDec = selectedPill.decoration! as ShapeDecoration;
          final selectedShadows = selectedDec.shadows ?? const <BoxShadow>[];
          if (isLightNormalGlass) {
            expect(selectedShadows.length, 1);
            expect(selectedShadows.first.color.r, closeTo(0.0, 0.001));
            expect(selectedShadows.first.color.g, closeTo(0.0, 0.001));
            expect(selectedShadows.first.color.b, closeTo(0.0, 0.001));
          } else {
            expect(
              selectedShadows,
              isEmpty,
              reason: 'Shadows must be removed in $label',
            );
          }

          final selectedShape = selectedDec.shape as StadiumBorder;
          if (isHighContrast) {
            expect(selectedShape.side.color, tokens.sepStrong);
            expect(selectedShape.side.width, 1.0);
          } else {
            expect(selectedShape.side, BorderSide.none);
          }

          final toggleRow = find.ancestor(
            of: topologyOption,
            matching: find.byType(Row),
          );
          final trackBox = tester.widget<DecoratedBox>(
            find
                .ancestor(
                  of: toggleRow.first,
                  matching: find.byType(DecoratedBox),
                )
                .first,
          );
          final trackDec = trackBox.decoration as ShapeDecoration;
          expect(trackDec.shadows ?? const <BoxShadow>[], isEmpty);
          final trackShape = trackDec.shape as StadiumBorder;
          if (isHighContrast) {
            expect(trackShape.side.color, tokens.sepStrong);
            expect(trackShape.side.width, 1.0);
          } else {
            expect(trackShape.side, BorderSide.none);
          }
          if (isSolidLike) {
            expect(trackDec.color!.a, closeTo(1.0, 0.001));
          }

          // 2. Degraded capability notice.
          final notice = find.byKey(const ValueKey('subagent-degraded-notice'));
          expect(notice, findsOneWidget);
          if (isSolidLike) {
            expect(
              find.descendant(
                of: notice,
                matching: find.byType(GrassBagFresnelGlassSurface),
              ),
              findsNothing,
            );
            final noticeDec = tester
                .widget<DecoratedBox>(
                  find.descendant(
                    of: notice,
                    matching: find.byType(DecoratedBox),
                  ),
                )
                .decoration as ShapeDecoration;
            expect(noticeDec.shadows ?? const <BoxShadow>[], isEmpty);
            expect(noticeDec.color!.a, closeTo(1.0, 0.001));
            final noticeShape = noticeDec.shape as RoundedSuperellipseBorder;
            if (isHighContrast) {
              expect(noticeShape.side.color, tokens.sepStrong);
              expect(noticeShape.side.width, 1.0);
            } else {
              expect(noticeShape.side, BorderSide.none);
            }
          } else {
            final noticeSurface = tester.widget<GrassBagFresnelGlassSurface>(
              find.descendant(
                of: notice,
                matching: find.byType(GrassBagFresnelGlassSurface),
              ),
            );
            expect(noticeSurface.innerWell, isTrue);
            expect(noticeSurface.elevated, isFalse);
          }

          // 3. Telemetry bar, root anchor, and subagent cards.
          final surfaces = tester
              .widgetList<GrassBagFresnelGlassSurface>(
                find.byType(GrassBagFresnelGlassSurface),
              )
              .where((s) => !s.innerWell)
              .toList();
          expect(surfaces.length, 5);
          for (final surface in surfaces) {
            expect(surface.elevated, isFalse);
            if (isSolidLike) {
              expect(surface.tintColor, tokens.cardSolid);
            } else {
              expect(surface.tintColor, isNull);
            }
          }

          // 4. Card internal divider.
          final runningNode =
              find.byKey(const ValueKey('subagent-tree-node-sub-run'));
          final dividers = tester
              .widgetList<Container>(
                find.descendant(
                  of: runningNode,
                  matching: find.byType(Container),
                ),
              )
              .where((c) =>
                  c.constraints != null &&
                  (c.constraints!.maxHeight == 0.5 ||
                      c.constraints!.maxHeight == 1.0) &&
                  c.color != null)
              .toList();
          expect(dividers, isNotEmpty);
          final divider = dividers.first;
          if (isHighContrast) {
            expect(divider.constraints!.maxHeight, 1.0);
            expect(divider.color, tokens.sepStrong);
          } else if (isSolidLike) {
            expect(divider.constraints!.maxHeight, 0.5);
            expect(divider.color, tokens.sep);
          } else {
            expect(divider.constraints!.maxHeight, 0.5);
            final expectedRgb = brightness == Brightness.dark ? 1.0 : 0.0;
            expect(divider.color!.r, closeTo(expectedRgb, 0.001));
            expect(divider.color!.g, closeTo(expectedRgb, 0.001));
            expect(divider.color!.b, closeTo(expectedRgb, 0.001));
          }

          // 5. Muted status tag ("已完成").
          final completedText = find.descendant(
            of: find.byKey(const ValueKey('subagent-tree-node-sub-done')),
            matching: find.text('已完成'),
          );
          expect(completedText, findsOneWidget);
          final tagBox = tester.widget<DecoratedBox>(
            find
                .ancestor(
                  of: completedText,
                  matching: find.byType(DecoratedBox),
                )
                .first,
          );
          final tagDec = tagBox.decoration as ShapeDecoration;
          expect(tagDec.shadows ?? const <BoxShadow>[], isEmpty);
          final tagShape = tagDec.shape as StadiumBorder;
          if (isHighContrast) {
            expect(tagShape.side.color, tokens.sepStrong);
            expect(tagShape.side.width, 1.0);
          } else {
            expect(tagShape.side, BorderSide.none);
          }
          if (isSolidLike) {
            expect(tagDec.color!.a, closeTo(1.0, 0.001));
          } else {
            final expectedRgb = brightness == Brightness.dark ? 1.0 : 0.0;
            expect(tagDec.color!.r, closeTo(expectedRgb, 0.001));
            expect(tagDec.color!.g, closeTo(expectedRgb, 0.001));
            expect(tagDec.color!.b, closeTo(expectedRgb, 0.001));
          }

          // 6. Live tail well.
          final tailWell =
              find.byKey(const ValueKey('subagent-tail-well-sub-run'));
          expect(tailWell, findsOneWidget);
          final wellBox = tester.widget<DecoratedBox>(
            find
                .descendant(
                  of: tailWell,
                  matching: find.byType(DecoratedBox),
                )
                .first,
          );
          final wellDec = wellBox.decoration as ShapeDecoration;
          expect(wellDec.shadows ?? const <BoxShadow>[], isEmpty);
          final wellShape = wellDec.shape as RoundedSuperellipseBorder;
          if (isHighContrast) {
            expect(wellShape.side.color, tokens.sepStrong);
            expect(wellShape.side.width, 1.0);
          } else {
            expect(wellShape.side, BorderSide.none);
          }
          if (isSolidLike) {
            expect(wellDec.color!.a, closeTo(1.0, 0.001));
          } else {
            expect(wellDec.color!.r, closeTo(0.0, 0.001));
            expect(wellDec.color!.g, closeTo(0.0, 0.001));
            expect(wellDec.color!.b, closeTo(0.0, 0.001));
          }
        });
      }
    }
  });
}
