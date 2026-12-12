import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbridge_client/gbridge_client.dart';
import 'package:grassbag/state/app_state.dart';
import 'package:grassbag/theme/grassbag_glass.dart';
import 'package:grassbag/theme/grassbag_theme.dart';
import 'package:grassbag/ui/chat/turn_process_widget.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() {
    GrassBagGlassConfig.thermalReliefLevel = 0;
  });

  group('Four-tier thermal relief & reactive glass step-down', () {
    test('applyThermalRelief preserves liquid at levels 0..1 and steps frosted (2) -> solid (3)', () {
      GrassBagGlassConfig.thermalReliefLevel = 0;
      expect(GrassBagGlassConfig.thermalReliefActive, isFalse);
      expect(GrassBagGlassConfig.shouldReduceKyantDispersion, isFalse);
      expect(
        GrassBagGlassConfig.applyThermalRelief(GrassBagGlassTier.liquid),
        GrassBagGlassTier.liquid,
      );
      expect(
        GrassBagGlassConfig.applyThermalRelief(GrassBagGlassTier.frosted),
        GrassBagGlassTier.frosted,
      );

      // Level 1 (MODERATE thermal / Power Save): KEEP Liquid Glass intact (single-pass Kyant0
      // stays cool), cap display to 60Hz and fast 3-channel prism!
      GrassBagGlassConfig.thermalReliefLevel = 1;
      expect(GrassBagGlassConfig.thermalReliefActive, isFalse);
      expect(GrassBagGlassConfig.shouldReduceKyantDispersion, isTrue);
      expect(
        GrassBagGlassConfig.applyThermalRelief(GrassBagGlassTier.liquid),
        GrassBagGlassTier.liquid,
      );
      expect(
        GrassBagGlassConfig.applyThermalRelief(GrassBagGlassTier.frosted),
        GrassBagGlassTier.frosted,
      );

      // Level 2 (SEVERE thermal): step liquid -> frosted
      GrassBagGlassConfig.thermalReliefLevel = 2;
      expect(GrassBagGlassConfig.thermalReliefActive, isTrue);
      expect(
        GrassBagGlassConfig.applyThermalRelief(GrassBagGlassTier.liquid),
        GrassBagGlassTier.frosted,
      );
      expect(
        GrassBagGlassConfig.applyThermalRelief(GrassBagGlassTier.frosted),
        GrassBagGlassTier.frosted,
      );
      expect(
        GrassBagGlassConfig.applyThermalRelief(GrassBagGlassTier.solid),
        GrassBagGlassTier.solid,
      );

      // Level 3 (CRITICAL+ thermal): emergency solid survival mode
      GrassBagGlassConfig.thermalReliefLevel = 3;
      expect(GrassBagGlassConfig.thermalReliefActive, isTrue);
      expect(
        GrassBagGlassConfig.applyThermalRelief(GrassBagGlassTier.liquid),
        GrassBagGlassTier.solid,
      );
      expect(
        GrassBagGlassConfig.applyThermalRelief(GrassBagGlassTier.frosted),
        GrassBagGlassTier.solid,
      );

      GrassBagGlassConfig.thermalReliefActive = false;
      expect(GrassBagGlassConfig.thermalReliefLevel, 0);
      expect(
        GrassBagGlassConfig.applyThermalRelief(GrassBagGlassTier.liquid),
        GrassBagGlassTier.liquid,
      );
    });

    test('GrassBagAppState keeps thermalGlassThrottled and thermalReliefLevel synchronized', () {
      const base = GrassBagAppState();
      expect(base.effectiveThermalReliefLevel, 0);

      final moderate = base.copyWith(thermalReliefLevel: 1);
      expect(moderate.effectiveThermalReliefLevel, 1);
      expect(moderate.thermalGlassThrottled, isFalse);

      final legacyThrottled = base.copyWith(thermalGlassThrottled: true);
      expect(legacyThrottled.effectiveThermalReliefLevel, 2);
      expect(legacyThrottled.thermalReliefLevel, 2);
      expect(legacyThrottled.thermalGlassThrottled, isTrue);

      final severe = base.copyWith(thermalReliefLevel: 2);
      expect(severe.effectiveThermalReliefLevel, 2);
      expect(severe.thermalGlassThrottled, isTrue);

      final critical = base.copyWith(thermalReliefLevel: 3);
      expect(critical.effectiveThermalReliefLevel, 3);
      expect(critical.thermalGlassThrottled, isTrue);

      final recovered = critical.copyWith(thermalReliefLevel: 0);
      expect(recovered.effectiveThermalReliefLevel, 0);
      expect(recovered.thermalGlassThrottled, isFalse);
    });

    testWidgets('resolveEffectiveGlassTier subscribes to GrassBagGlassTierScope transitions', (
      tester,
    ) async {
      final observed = <GrassBagGlassTier>[];
      final scopeTier = ValueNotifier<GrassBagGlassTier>(GrassBagGlassTier.liquid);
      addTearDown(scopeTier.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
          home: ValueListenableBuilder<GrassBagGlassTier>(
            valueListenable: scopeTier,
            builder: (_, tier, __) => GrassBagGlassTierScope(
              tier: tier,
              child: Builder(
                builder: (ctx) {
                  observed.add(resolveEffectiveGlassTier(ctx, GrassBagGlassTier.liquid));
                  return const SizedBox.shrink();
                },
              ),
            ),
          ),
        ),
      );
      expect(observed.last, GrassBagGlassTier.liquid);

      GrassBagGlassConfig.thermalReliefLevel = 2;
      scopeTier.value = GrassBagGlassTier.frosted;
      await tester.pump();
      expect(observed.last, GrassBagGlassTier.frosted);

      GrassBagGlassConfig.thermalReliefLevel = 3;
      scopeTier.value = GrassBagGlassTier.solid;
      await tester.pump();
      expect(observed.last, GrassBagGlassTier.solid);
    });
  });

  group('Memory pressure cache & long-history trimming', () {
    test('handleMemoryPressure(severe: true) trims idle 60-turn history to 40 turns with cursor', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      final manyTurns = List<NormalizedTurn>.generate(
        60,
        (i) => NormalizedTurn(
          turnId: 'turn-${i + 1}',
          seqStart: (i + 1) * 10,
          seqEnd: (i + 1) * 10 + 5,
          status: 'completed',
          userMessage: NormalizedUserMessage(id: 'u-${i + 1}', text: 'Prompt ${i + 1}'),
          assistantText: 'Answer ${i + 1}',
        ),
      );
      ctrl.state = ctrl.state.copyWith(
        activeSessionId: 'sess-long',
        turns: manyTurns,
        hasMoreTurns: false,
        isStreaming: false,
      );

      ctrl.handleMemoryPressure(severe: true);
      final after = container.read(appProvider);
      expect(after.turns.length, 40);
      expect(after.turns.first.turnId, 'turn-21');
      expect(after.turns.last.turnId, 'turn-60');
      expect(after.hasMoreTurns, isTrue);
      expect(after.turnsNextCursor, '210');
    });

    test('handleMemoryPressure(severe: true) never truncates an actively streaming session', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ctrl = container.read(appProvider.notifier);

      final manyTurns = List<NormalizedTurn>.generate(
        50,
        (i) => NormalizedTurn(
          turnId: 'turn-${i + 1}',
          seqStart: (i + 1) * 10,
          seqEnd: (i + 1) * 10 + 5,
          status: i == 49 ? 'streaming' : 'completed',
          userMessage: NormalizedUserMessage(id: 'u-${i + 1}', text: 'Prompt ${i + 1}'),
          assistantText: 'Answer ${i + 1}',
        ),
      );
      ctrl.state = ctrl.state.copyWith(
        activeSessionId: 'sess-live',
        turns: manyTurns,
        isStreaming: true,
      );

      ctrl.handleMemoryPressure(severe: true);
      expect(container.read(appProvider).turns.length, 50);
    });
  });

  group('Zero-saveLayer thinking ticker & incremental streaming code block', () {
    testWidgets('live thinking ticker uses zero-saveLayer gradient overlay (no ShaderMask)', (
      tester,
    ) async {
      final turn = NormalizedTurn(
        turnId: 'turn-think',
        status: 'streaming',
        userMessage: const NormalizedUserMessage(id: 'u-1', text: 'Analyze this'),
        steps: const [
          ReasoningStep(
            id: 'reason-live-1',
            text: 'First line of deep reasoning\nSecond line of deep reasoning\nThird line streaming now',
            collapsedPreview: 'First line of deep reasoning',
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: TurnView(
                  turn: turn,
                  turnIndex: 0,
                  isLastTurn: true,
                  animateEntrance: false,
                  onOpenTerminal: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final tickerFinder = find.byKey(const ValueKey('thinking-live-ticker'));
      expect(tickerFinder, findsOneWidget);
      expect(
        find.descendant(of: tickerFinder, matching: find.byType(ShaderMask)),
        findsNothing,
      );
    });

    testWidgets('streaming fenced code block updates monotonically across lines & block comments', (
      tester,
    ) async {
      final chunks = <String>[
        '```dart\n/* block comment\n',
        '```dart\n/* block comment\nstill inside comment */\nfinal count = 1;',
        '```dart\n/* block comment\nstill inside comment */\nfinal count = 1;\nfinal done = true;\n```',
      ];

      for (var i = 0; i < chunks.length; i++) {
        final turn = NormalizedTurn(
          turnId: 'turn-code',
          status: i == chunks.length - 1 ? 'completed' : 'streaming',
          userMessage: const NormalizedUserMessage(id: 'u-code', text: 'Write code'),
          assistantText: chunks[i],
        );
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.dark).toMaterialTheme(),
              home: Scaffold(
                body: SingleChildScrollView(
                  child: TurnView(
                    turn: turn,
                    turnIndex: 0,
                    isLastTurn: true,
                    animateEntrance: false,
                    onOpenTerminal: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 60));
      }
      await tester.pumpAndSettle();

      expect(find.textContaining('final done = true;', findRichText: true), findsOneWidget);
    });
  });
}
